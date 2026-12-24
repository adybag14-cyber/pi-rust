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
    .{ "test_multiline_markdown_instruction_argv_survives_reload", multilineInstructionFlags },
    .{ "test_text_filters_terminal_controls_and_preserves_json", controls },
    .{ "test_agent_dir_precedence_and_profile_isolation", profiles },
    .{ "test_auth_check_is_local_redacted_and_has_exact_status_codes", authStatus },
    .{ "test_auth_commands_never_become_prompts_or_emit_secrets", authBoundary },
    .{ "test_local_auth_login_logout_change_only_the_explicit_profile_and_provider", authProfileMutations },
    .{ "test_agent_dir_subcommands_sessions_and_literal_double_dash", profileStorage },
    .{ "test_package_project_local_remove_and_uninstall_preserve_registered_identity_and_rollback", projectLocalUnregisterIdentity },
    .{ "test_package_remove_and_uninstall_match_only_portable_nested_registered_paths", nestedUnregisterIdentity },
    .{ "test_package_remove_and_uninstall_accept_bare_portable_nested_registered_paths", bareNestedUnregisterIdentity },
    .{ "test_package_uninstall_unregisters_only_the_selected_local_source", uninstallLocalSource },
    .{ "test_max_thinking_guidance_is_available_and_cycles_back_to_off", thinking },
    .{ "test_settings_layers_and_tool_modifiers", settings },
    .{ "test_explicit_markdown_wins_configured_and_registered_name_collisions_across_reload", explicitMarkdownCollisions },
    .{ "test_repl_quiet_startup_keeps_replies_and_honours_verbose_override", quietStartup },
    .{ "test_turn_limit_is_not_reported_as_a_final_answer", turns },
    .{ "test_local_package_lifecycle_manifest_scope_and_no_execution", localPackage },
    .{ "test_local_package_commands_keep_same_name_registries_separate", scopedSameNamePackageCommands },
    .{ "test_registered_empty_pi_skill_is_available_only_in_the_trusted_scope_across_reload", registeredEmptyPiSkills },
    .{ "test_posix_registered_empty_pi_prompt_executes_and_retains_last_good", registeredEmptyPiPromptReloadExecution },
    .{ "test_registered_package_identity_project_filter_shadows_personal_duplicate_only", packageIdentity },
    .{ "test_configured_prompt_files_are_scoped_and_respect_explicit_discovery", configuredPrompts },
    .{ "test_posix_prompt_precedence_and_reload_execute_last_good_selection", promptPrecedenceReloadExecution },
    .{ "test_declared_prompt_and_skill_directories_keep_scope_order_and_explicit_invocation", configuredResourceDirectories },
    .{ "test_explicit_skill_and_prompt_paths_classify_owned_files_and_directories_offline", explicitResourceKinds },
    .{ "test_discovery_flags_gate_configured_and_registered_markdown_across_reload", configuredRegisteredDiscoveryFlags },
    .{ "test_short_skill_and_prompt_discovery_flags_keep_first_explicit_sibling_winners_across_reload", combinedDiscoveryFlagsKeepSiblingWinners },
    .{ "test_explicit_resource_kind_guard_keeps_names_and_legacy_explicit_paths", explicitResourceControls },
    .{ "test_legacy_explicit_sibling_prompt_refuses_reserved_file_stem", legacyReservedSiblingPrompt },
    .{ "test_legacy_explicit_sibling_prompt_refuses_stemless_leaf_after_markdown_validation", legacyStemlessSiblingPrompt },
    .{ "test_configured_resource_filters_are_scope_local_and_never_expand_roots", configuredResourceFilters },
    .{ "test_explicit_owned_prompt_file_rejects_missing_stem", explicitOwnedStemlessPrompt },
    .{ "test_local_package_config_controls_only_selected_categories", configurePackage },
    .{ "test_registered_empty_pi_conventional_palettes_reach_native_startup_and_reload", registeredEmptyPiPalettes },
    .{ "test_project_package_palette_opt_ins_reach_native_startup_and_reload", projectPackagePaletteOptIns },
    .{ "test_plain_project_package_identities_reach_native_startup_and_reload", projectPlainPackageOptIns },
    .{ "test_profile_package_sources_only_narrow_registered_read_only_resources", profilePackageSelection },
    .{ "test_local_package_configuration_filters_an_exact_declared_file", configureResourceFile },
    .{ "test_local_package_per_file_config_accepts_one_portable_dot_alias", configureResourceAlias },
    .{ "test_local_package_resource_inventory_reports_only_declared_choices", listResourceFiles },
    .{ "test_local_package_resource_inventory_inspects_only_the_named_category", listResourceCategory },
    .{ "test_rejects_bad_package_paths_and_preserves_registry", badPackage },
    .{ "test_local_package_update_matches_one_direct_registered_source", updatePackageDirectSource },
    .{ "test_foreground_bare_debug_stays_local_but_suffixed_template_runs", foregroundLocalDebug },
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

fn promptPrecedenceReloadExecution(ctx: *Case) !void {
    const builtin = @import("builtin");
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const terminal = if (builtin.os.tag == .windows) @import("windows_pty.zig") else @import("posix_pty.zig");

    const owner = "agent/settings.json";
    const initial = "{\"prompts\":[\"first/owned-profile.md\",\"first/owned-explicit.md\"]}";
    const replacement = "{\"prompts\":[\"next/owned-profile.md\",\"first/owned-explicit.md\"]}";
    const malformed = "{\"prompts\":true}";
    const archive = "owned-prompt-reload.jsonl";
    const good_id = "owned-prompt-valid-write";
    const bad_id = "owned-prompt-invalid-write";
    const good_ack = "Fictional settings written.";
    const bad_ack = "Fictional invalid list written.";
    const good_receipt = try std.fmt.allocPrint(ctx.a, "Wrote {d} bytes to {s}", .{ replacement.len, owner });
    const bad_receipt = try std.fmt.allocPrint(ctx.a, "Wrote {d} bytes to {s}", .{ malformed.len, owner });

    try ctx.env.put("PI_OFFLINE", "1");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write(owner, initial);
    try ctx.write("agent/prompts/owned-profile.md", "Unselected ambient profile body.");
    try ctx.write("agent/prompts/owned-explicit.md", "Unselected ambient explicit body.");
    try ctx.write("agent/first/owned-explicit.md", "Unselected configured explicit body.");
    try ctx.write("agent/first/owned-profile.md", "---\ndescription: Old owner selection\n---\nPROFILE-FIRST $1");
    try ctx.write("agent/next/owned-profile.md", "---\ndescription: 'true'\n---\nPROFILE-NEXT $1");
    try ctx.write("explicit/owned-explicit.md", "---\ndescription: true\n---\nEXPLICIT-ONLY $1");

    try ctx.answersValue(.{
        .{ .content = "Explicit before fixture." },
        .{ .content = "Profile before fixture." },
        .{ .tool_calls = .{.{ .id = good_id, .name = "write", .arguments = .{ .path = owner, .content = replacement } }} },
        .{ .content = good_ack, .expect = .{ .streaming = false, .last_contains = good_receipt, .last_tool_call_id = good_id, .last_is_error = false } },
        .{ .content = "Profile reloaded fixture." },
        .{ .tool_calls = .{.{ .id = bad_id, .name = "write", .arguments = .{ .path = owner, .content = malformed } }} },
        .{ .content = bad_ack, .expect = .{ .streaming = false, .last_contains = bad_receipt, .last_tool_call_id = bad_id, .last_is_error = false } },
        .{ .content = "Profile retained fixture." },
        .{ .content = "Explicit retained fixture." },
    });
    const result = try terminal.run(ctx, .{
        .session = archive,
        .timeout_ms = 16000,
        .flags = &.{
            "--approve",          "--tools",           "write",                        "--prefer-configured-resources",     "--no-skills",
            "--no-context-files", "--no-themes",       "--no-mcp",                     "--no-default-append-system-prompt", "--system-prompt",
            "Fictional system",   "--prompt-template", "./explicit/owned-explicit.md",
        },
        .stages = &.{
            .{ .keys = "/commands\r" },
            .{ .wait_for = .prompt, .keys = "/owned-explicit before\r" },
            .{ .wait_for = .prompt, .keys = "/owned-profile before\r" },
            .{ .wait_for = .prompt, .keys = "Change fictional prompt selection.\r" },
            .{ .wait_for = .{ .saw = good_ack }, .keys = "/commands\r" },
            .{ .wait_for = .prompt, .keys = "/reload\r" },
            .{ .wait_for = .prompt, .keys = "/commands\r" },
            .{ .wait_for = .prompt, .keys = "/owned-profile renewed\r" },
            .{ .wait_for = .prompt, .keys = "Break fictional prompt selection.\r" },
            .{ .wait_for = .{ .saw = bad_ack }, .keys = "/commands\r" },
            .{ .wait_for = .prompt, .keys = "/reload\r" },
            .{ .wait_for = .prompt, .keys = "/commands\r" },
            .{ .wait_for = .prompt, .keys = "/owned-profile retained\r" },
            .{ .wait_for = .prompt, .keys = "/owned-explicit retained\r" },
            .{ .wait_for = .prompt, .keys = "/quit\r" },
        },
    });
    try expect(result.term == .exited and result.term.exited == 0);
    const good = "Reloaded: 0 context file(s), 0 skill(s), 2 template(s)";
    const bad = "InvalidConfiguredPromptList";
    const good_at = std.mem.indexOf(u8, result.output, good) orelse return error.MissingOwnedPromptReload;
    const bad_at = std.mem.indexOfPos(u8, result.output, good_at + good.len, bad) orelse return error.MissingOwnedPromptReloadRefusal;
    const before = result.output[0..good_at];
    const reloaded = result.output[good_at..bad_at];
    const retained = result.output[bad_at..];
    try has(before, good_ack);
    try has(reloaded, bad_ack);
    try has(before, "/owned-profile [user] Old owner selection");
    try has(reloaded, "/owned-profile [user] true");
    try has(retained, "/owned-profile [user] true");
    for ([_][]const u8{ before, reloaded, retained }) |phase|
        try has(phase, "/owned-explicit [temporary] EXPLICIT-ONLY $1");
    try not(result.output, "MockExhausted");

    try ctx.expectUsers(archive, &.{
        "EXPLICIT-ONLY before",
        "PROFILE-FIRST before",
        "Change fictional prompt selection.",
        "PROFILE-NEXT renewed",
        "Break fictional prompt selection.",
        "PROFILE-NEXT retained",
        "EXPLICIT-ONLY retained",
    });
    try eql(malformed, try ctx.read(owner));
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

fn configuredRegisteredDiscoveryFlags(ctx: *Case) !void {
    const Fixture = struct {
        const Row = struct { name: []const u8, path: []const u8 };
        const Typed = struct { source: []const u8, skills: []const []const u8, prompts: []const []const u8 };

        fn body(case: *Case, path: []const u8, description: []const u8) !void {
            try case.write(path, try std.fmt.allocPrint(case.a, "---\ndescription: {s}\n---\nOwned fictional Markdown.\n", .{description}));
        }

        fn key(case: *Case, canonical: []const u8) ![]const u8 {
            return std.fmt.allocPrint(case.a, "path:{s}", .{canonical});
        }

        fn report(case: *Case, raw: []const u8) ![]const []const u8 {
            var rows: std.ArrayList([]const u8) = .empty;
            var lines = std.mem.splitScalar(u8, raw, '\n');
            while (lines.next()) |line| {
                const skill = std.mem.indexOf(u8, line, "/skill:fg-");
                const start = skill orelse (std.mem.indexOf(u8, line, "/fg-") orelse continue);
                try rows.append(case.a, std.mem.trimEnd(u8, line[start..], "\r"));
            }
            return rows.items;
        }

        fn check(case: *Case, flags: []const []const u8, wanted: []const []const u8) !void {
            const out = try case.pi(flags, .{ .input = "/commands\n/reload\n/commands\n/quit\n" });
            const reload = std.mem.indexOf(u8, out.stdout, "Reloaded: ") orelse return error.MissingFixtureReload;
            const before = try report(case, out.stdout[0..reload]);
            const after = try report(case, out.stdout[reload..]);
            try std.testing.expectEqual(wanted.len, before.len);
            try std.testing.expectEqual(wanted.len, after.len);
            for (before, after) |first, second| try eql(first, second);
            for (wanted) |row| {
                var count: usize = 0;
                for (before) |found| {
                    if (Case.eql(row, found)) count += 1;
                }
                try std.testing.expectEqual(@as(usize, 1), count);
            }
            try not(out.stdout, "UNEXPECTED_FIXTURE_TURN");
        }

        fn rejectedBody(case: *Case, flags: []const []const u8, name: []const u8) !void {
            const out = try case.pi(flags, .{ .input = "/quit\n", .success = false });
            try has(out.stderr, name);
            try not(out.stdout, "UNEXPECTED_FIXTURE_TURN");
        }
    };

    try ctx.env.put("NO_COLOR", "1");
    try ctx.answers(&.{"UNEXPECTED_FIXTURE_TURN"});
    const shared_name = "@fixture/shared-discovery";
    const twin_name = "@fixture/twin-discovery";
    const shared_project_skill = "shared-flags/declared/fg-shared-project-skill.md";
    const shared_personal_prompt = "shared-flags/declared/fg-shadow-note.md";
    const project_config_skill = ".pi/chosen/fg-project-config-skill.md";
    const project_config_prompt = ".pi/chosen/fg-project-config-note.md";
    const personal_package_prompt = "personal-flags/declared/fg-user-note.md";
    const personal_config_prompt = "agent/chosen/fg-rank-note.md";
    try ctx.write("shared-flags/package.json",
        \\{"name":"@fixture/shared-discovery","pi":{"skills":["declared/fg-shared-project-skill.md","declared/fg-shadow-skill.md"],"prompts":["declared/fg-shadow-note.md"]}}
    );
    try ctx.write("personal-flags/package.json",
        \\{"name":"@fixture/twin-discovery","pi":{"skills":["declared/fg-user-skill.md"],"prompts":["declared/fg-user-note.md"]}}
    );
    try ctx.write("project-flags/package.json",
        \\{"name":"@fixture/twin-discovery","pi":{"skills":["declared/fg-rank-skill.md","declared/fg-project-skill.md"],"prompts":["declared/fg-rank-note.md","declared/fg-project-note.md"]}}
    );
    for ([_]struct { path: []const u8, description: []const u8 }{
        .{ .path = shared_project_skill, .description = "shared project skill" },
        .{ .path = "shared-flags/declared/fg-shadow-skill.md", .description = "shared personal skill" },
        .{ .path = shared_personal_prompt, .description = "shared personal prompt" },
        .{ .path = "personal-flags/declared/fg-user-skill.md", .description = "personal package skill" },
        .{ .path = personal_package_prompt, .description = "personal package prompt" },
        .{ .path = "project-flags/declared/fg-rank-skill.md", .description = "project package rank skill" },
        .{ .path = "project-flags/declared/fg-rank-note.md", .description = "project package rank prompt" },
        .{ .path = "project-flags/declared/fg-project-skill.md", .description = "project package skill" },
        .{ .path = "project-flags/declared/fg-project-note.md", .description = "project package prompt" },
        .{ .path = project_config_skill, .description = "project configured skill" },
        .{ .path = project_config_prompt, .description = "project configured prompt" },
        .{ .path = "agent/chosen/fg-rank-skill.md", .description = "user configured rank skill" },
        .{ .path = personal_config_prompt, .description = "user configured rank prompt" },
        .{ .path = "temporary/fg-temp-skill.md", .description = "temporary skill" },
        .{ .path = "temporary/fg-temp-note.md", .description = "temporary prompt" },
    }) |item| try Fixture.body(ctx, item.path, item.description);

    const shared = try ctx.dir.realPathFileAlloc(ctx.io, "shared-flags", ctx.a);
    const personal = try ctx.dir.realPathFileAlloc(ctx.io, "personal-flags", ctx.a);
    const project = try ctx.dir.realPathFileAlloc(ctx.io, "project-flags", ctx.a);
    const personal_registry = try std.json.Stringify.valueAlloc(ctx.a, [_]Fixture.Row{
        .{ .name = shared_name, .path = shared },
        .{ .name = twin_name, .path = personal },
    }, .{});
    const project_registry = try std.json.Stringify.valueAlloc(ctx.a, [_]Fixture.Row{
        .{ .name = shared_name, .path = shared },
        .{ .name = twin_name, .path = project },
    }, .{});
    try ctx.write("agent/packages.json", personal_registry);
    try ctx.write(".pi/packages.json", project_registry);
    const shared_key = try Fixture.key(ctx, shared);
    const personal_settings = try std.json.Stringify.valueAlloc(ctx.a, .{
        .skills = [_][]const u8{"chosen/fg-rank-skill.md"},
        .prompts = [_][]const u8{"chosen/fg-rank-note.md"},
        .packages = [_]Fixture.Typed{
            .{ .source = shared_key, .skills = &.{"declared/fg-shadow-skill.md"}, .prompts = &.{"declared/fg-shadow-note.md"} },
            .{ .source = try Fixture.key(ctx, personal), .skills = &.{"declared/fg-user-skill.md"}, .prompts = &.{"declared/fg-user-note.md"} },
        },
    }, .{});
    const project_settings = try std.json.Stringify.valueAlloc(ctx.a, .{
        .skills = [_][]const u8{"chosen/fg-project-config-skill.md"},
        .prompts = [_][]const u8{"chosen/fg-project-config-note.md"},
        .packages = [_]Fixture.Typed{
            .{ .source = shared_key, .skills = &.{"declared/fg-shared-project-skill.md"}, .prompts = &.{} },
            .{
                .source = try Fixture.key(ctx, project),
                .skills = &.{ "declared/fg-rank-skill.md", "declared/fg-project-skill.md" },
                .prompts = &.{ "declared/fg-rank-note.md", "declared/fg-project-note.md" },
            },
        },
    }, .{});
    try ctx.write("agent/settings.json", personal_settings);
    try ctx.write(".pi/settings.json", project_settings);

    const base = [_][]const u8{
        "-i",
        "--no-session",
        "--no-context-files",
        "--no-tools",
        "--no-themes",
        "--project-package-member-filters",
        "--skill",
        "temporary/fg-temp-skill.md",
        "--prompt-template",
        "temporary/fg-temp-note.md",
    };
    const approved = base ++ [_][]const u8{ "--approve", "--prefer-configured-resources" };
    const temporary = &[_][]const u8{
        "/skill:fg-temp-skill [temporary] temporary skill",
        "/fg-temp-note [temporary] temporary prompt",
    };
    const trusted_skills = &[_][]const u8{
        "/skill:fg-project-config-skill [project] project configured skill",
        "/skill:fg-shared-project-skill [project] shared project skill",
        "/skill:fg-project-skill [project] project package skill",
        "/skill:fg-user-skill [user] personal package skill",
    };
    const trusted_prompts = &[_][]const u8{
        "/fg-project-config-note [project] project configured prompt",
        "/fg-project-note [project] project package prompt",
        "/fg-user-note [user] personal package prompt",
    };
    const ranked_skill = "/skill:fg-rank-skill [user] user configured rank skill";
    const ranked_prompt = "/fg-rank-note [user] user configured rank prompt";
    const full = try std.mem.concat(ctx.a, []const u8, &.{ temporary, trusted_skills, trusted_prompts, &.{ ranked_skill, ranked_prompt } });
    try Fixture.check(ctx, &approved, full);

    // The installed rows encounter these names first. Only the opted
    // configured rank should replace their catalog slots and descriptions.
    const ordinary = try std.mem.concat(ctx.a, []const u8, &.{
        temporary,
        trusted_skills,
        trusted_prompts,
        &.{
            "/skill:fg-rank-skill [project] project package rank skill",
            "/fg-rank-note [project] project package rank prompt",
        },
    });
    try Fixture.check(ctx, &(base ++ [_][]const u8{"--approve"}), ordinary);

    // The selected ordinary file is valid Markdown by path and metadata,
    // but not by body. Its enabled control must hit the exact decoder.
    try ctx.write(shared_project_skill, "\xff");
    try Fixture.rejectedBody(ctx, &approved, "InvalidSkillEncoding");
    try ctx.write(project_config_skill, "\xff");
    // With no skills, the installed shared row is exhausted (prompts: []).
    // Reviving its personal twin would now hit this enabled-category poison.
    try ctx.write(shared_personal_prompt, "\xff");
    const prompts_only = try std.mem.concat(ctx.a, []const u8, &.{ temporary, trusted_prompts, &.{ranked_prompt} });
    for ([_][]const u8{ "--no-skills", "-ns" }) |flag| {
        try Fixture.check(ctx, &(approved ++ [_][]const u8{flag}), prompts_only);
    }
    try Fixture.body(ctx, shared_project_skill, "shared project skill");
    try Fixture.body(ctx, project_config_skill, "project configured skill");
    try Fixture.body(ctx, shared_personal_prompt, "shared personal prompt");

    try ctx.write(personal_package_prompt, "\xff");
    try Fixture.rejectedBody(ctx, &approved, "InvalidMarkdown");
    try ctx.write(personal_config_prompt, "\xff");
    const skills_only = try std.mem.concat(ctx.a, []const u8, &.{ temporary, trusted_skills, &.{ranked_skill} });
    for ([_][]const u8{ "--no-prompt-templates", "-np" }) |flag| {
        try Fixture.check(ctx, &(approved ++ [_][]const u8{flag}), skills_only);
    }
    try Fixture.body(ctx, personal_package_prompt, "personal package prompt");
    try Fixture.body(ctx, personal_config_prompt, "user configured rank prompt");

    // No approval must keep project configuration and registrations inert.
    try ctx.write(project_config_prompt, "\xff");
    try Fixture.rejectedBody(ctx, &approved, "InvalidMarkdown");
    const untrusted = try std.mem.concat(ctx.a, []const u8, &.{
        temporary,
        &.{
            ranked_skill,
            ranked_prompt,
            "/skill:fg-user-skill [user] personal package skill",
            "/fg-user-note [user] personal package prompt",
            "/skill:fg-shadow-skill [user] shared personal skill",
            "/fg-shadow-note [user] shared personal prompt",
        },
    });
    try Fixture.check(ctx, &(base ++ [_][]const u8{ "--no-approve", "--prefer-configured-resources" }), untrusted);

    try eql(personal_registry, try ctx.read("agent/packages.json"));
    try eql(project_registry, try ctx.read(".pi/packages.json"));
    try eql(personal_settings, try ctx.read("agent/settings.json"));
    try eql(project_settings, try ctx.read(".pi/settings.json"));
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

fn legacyReservedSiblingPrompt(ctx: *Case) !void {
    try ctx.write("sibling/ordinary-note.md", "ordinary fixture prompt");
    try ctx.write("sibling/help.md", "reserved fixture prompt");
    try ctx.makeDir("child");
    try ctx.env.put("PI_OFFLINE", "1");
    const base = [_][]const u8{
        "--no-session", "--no-context-files", "--no-skills", "--no-prompt-templates", "--mode", "rpc",
    };
    const ordinary = try ctx.pi(&(base ++ [_][]const u8{ "--prompt-template", "../sibling/ordinary-note.md" }), .{
        .cwd = "child",
        .input = commands,
    });
    const rows = try ctx.jsonLines(ordinary.stdout);
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    const items = (try field(try Case.data(rows[0]), "commands")).array.items;
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try eql("ordinary-note", try text(items[0], "name"));

    for ([_][]const u8{ "../sibling/help.md", try ctx.path("sibling/help.md") }) |path| {
        const rejected = try ctx.pi(&(base ++ [_][]const u8{ "--prompt-template", path }), .{
            .cwd = "child",
            .input = commands,
            .success = false,
        });
        try eql("", rejected.stdout);
        try has(rejected.stderr, "NoResourcesAtPath");
    }

    // The same explicit file still takes its original Markdown check first.
    try ctx.write("sibling/help.md", "\xff");
    const unreadable = try ctx.pi(&(base ++ [_][]const u8{ "--prompt-template", "../sibling/help.md" }), .{
        .cwd = "child",
        .input = commands,
        .success = false,
    });
    try eql("", unreadable.stdout);
    try has(unreadable.stderr, "InvalidMarkdown");
    try not(unreadable.stderr, "NoResourcesAtPath");
}

fn legacyStemlessSiblingPrompt(ctx: *Case) !void {
    try ctx.write("sibling/.hidden.md", "");
    try ctx.write("sibling/.md", "Fictional Markdown without a filename stem.");
    try ctx.makeDir("child");
    try ctx.env.put("PI_OFFLINE", "1");
    try ctx.answers(&.{});
    const base = [_][]const u8{
        "--no-session", "--no-context-files", "--no-skills", "--no-prompt-templates", "--mode", "rpc",
    };

    const hidden = try ctx.pi(&(base ++ [_][]const u8{ "--prompt-template", "../sibling/.hidden.md" }), .{
        .cwd = "child",
        .input = commands,
    });
    const rows = try ctx.jsonLines(hidden.stdout);
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    const items = (try field(try Case.data(rows[0]), "commands")).array.items;
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try eql(".hidden", try text(items[0], "name"));
    try eql("temporary", try text(try field(items[0], "sourceInfo"), "scope"));

    const flags = &(base ++ [_][]const u8{ "--prompt-template", "../sibling/.md" });
    const refused = try ctx.pi(flags, .{ .cwd = "child", .input = commands, .success = false });
    try expect(refused.term == .exited and refused.term.exited == 1);
    try eql("", refused.stdout);
    try has(refused.stderr, "NoResourcesAtPath");
    try not(refused.stderr, "InvalidMarkdown");

    try ctx.write("sibling/.md", "\xff");
    const malformed = try ctx.pi(flags, .{ .cwd = "child", .input = commands, .success = false });
    try expect(malformed.term == .exited and malformed.term.exited == 1);
    try eql("", malformed.stdout);
    try has(malformed.stderr, "InvalidMarkdown");
    try not(malformed.stderr, "NoResourcesAtPath");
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

fn foregroundLocalDebug(ctx: *Case) !void {
    const entered = "Admitted debug template words";
    const reply = "Fictional suffixed prompt response.";
    const archive = "foreground-debug-fixture.jsonl";
    try ctx.env.put("PI_OFFLINE", "1");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write("agent/settings.json", "{\"prompts\":[\"chosen/debug.md\"]}");
    try ctx.write("agent/chosen/debug.md", "---\ndescription: Configured debug template\n---\nAdmitted debug template $1");
    try ctx.answersValue(.{
        .{ .content = reply, .expect = .{ .last_contains = entered } },
    });
    const out = try ctx.pi(&.{
        "-i",                 "--session",   archive,    "--no-approve",                      "--no-tools",      "--no-skills",
        "--no-context-files", "--no-themes", "--no-mcp", "--no-default-append-system-prompt", "--system-prompt", "Fictional system",
    }, .{ .input = "/commands\n/debug\n/debug words\n/quit\n" });
    try has(out.stdout, "/debug [user] Configured debug template");
    try has(out.stdout, "Debug is unavailable. Nothing was sent.");
    try has(out.stdout, reply);
    try not(out.stdout, "MockExhausted");
    try not(out.stderr, "MockExhausted");
    try ctx.expectUsers(archive, &.{entered});
}

fn explicitOwnedStemlessPrompt(ctx: *Case) !void {
    try ctx.env.put("PI_OFFLINE", "1");
    try ctx.answers(&.{});
    const stemless_body = "plain fictional Markdown with no filename stem";
    const hidden_body = "plain fictional Markdown with a hidden filename stem";
    const base = [_][]const u8{
        "--no-session", "--no-context-files", "--no-skills", "--no-prompt-templates", "--no-approve", "--mode", "rpc",
    };
    for ([_][]const u8{ "stemless-plain-cwd", "stemless cwd with space" }) |case_cwd| {
        const stemless_path = try std.fs.path.join(ctx.a, &.{ case_cwd, ".md" });
        const hidden_path = try std.fs.path.join(ctx.a, &.{ case_cwd, ".hidden.md" });
        try ctx.write(stemless_path, stemless_body);
        try ctx.write(hidden_path, hidden_body);

        const kept = try ctx.pi(&(base ++ [_][]const u8{ "--prompt-template", "./.hidden.md" }), .{
            .cwd = case_cwd,
            .input = commands,
        });
        const rows = try ctx.jsonLines(kept.stdout);
        try std.testing.expectEqual(@as(usize, 1), rows.len);
        const listed = (try field(try Case.data(rows[0]), "commands")).array.items;
        try std.testing.expectEqual(@as(usize, 1), listed.len);
        try eql(".hidden", try text(listed[0], "name"));
        try eql("temporary", try text(try field(listed[0], "sourceInfo"), "scope"));

        const refused = try ctx.pi(&(base ++ [_][]const u8{ "--prompt-template", "./.md" }), .{
            .cwd = case_cwd,
            .input = commands,
            .success = false,
        });
        try expect(refused.term == .exited and refused.term.exited == 1);
        try eql("", refused.stdout);
        try has(refused.stderr, "NoResourcesAtPath");
        try not(refused.stderr, "InvalidMarkdown");
        try eql(stemless_body, try ctx.read(stemless_path));
        try eql(hidden_body, try ctx.read(hidden_path));
    }

    // The already admitted leaf still reports the old encoding error first.
    const malformed_path = "stemless-plain-cwd/.md";
    try ctx.write(malformed_path, "\xff");
    const malformed = try ctx.pi(&(base ++ [_][]const u8{ "--prompt-template", "./.md" }), .{
        .cwd = "stemless-plain-cwd",
        .input = commands,
        .success = false,
    });
    try expect(malformed.term == .exited and malformed.term.exited == 1);
    try eql("", malformed.stdout);
    try has(malformed.stderr, "InvalidMarkdown");
    try not(malformed.stderr, "NoResourcesAtPath");
    try eql("\xff", try ctx.read(malformed_path));
    try expect((try ctx.sessionFiles()).len == 0);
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

fn multilineInstructionFlags(ctx: *Case) !void {
    const preamble = "---\nFictional selected system.\n---";
    const addendum = "---\r\nFictional first explicit addendum.\r\n---";
    const final = "Fictional last explicit addendum.";
    const expected = preamble ++ "\n\n" ++ addendum ++ "\n\n" ++ final;
    const shadowed = "Malformed fictional conventional instructions.\xff";
    try ctx.write("agent/SYSTEM.md", shadowed);
    try ctx.write("agent/APPEND_SYSTEM.md", shadowed);
    try ctx.env.put("NO_COLOR", "1");

    const before = "Fictional request before reload.";
    const after = "Fictional request after reload.";
    const before_reply = "Matched exact instruction bytes before reload.";
    const after_reply = "Matched exact instruction bytes after reload.";
    const no_tools = [_][]const u8{};
    try ctx.answersValue(.{
        .{ .content = before_reply, .expect = .{ .system_equals = expected, .last_contains = before, .tools = no_tools } },
        .{ .content = after_reply, .expect = .{ .system_equals = expected, .last_contains = after, .tools = no_tools } },
    });
    const result = try ctx.pi(&.{
        "-i",
        "--no-session",
        "--no-approve",
        "--system-prompt",
        preamble,
        "--no-tools",
        "--append-system-prompt",
        addendum,
        "--no-default-append-system-prompt",
        "--append-system-prompt",
        final,
        "--no-context-files",
        "--thinking",
        "off",
        "--no-skills",
        "--no-prompt-templates",
        "--no-themes",
        "--no-mcp",
    }, .{ .input = before ++ "\n/reload\n" ++ after ++ "\n/quit\n" });
    const status = "Reloaded: 0 context file(s), 0 skill(s), 0 template(s)";
    const reloaded = std.mem.indexOf(u8, result.stdout, status) orelse return error.MissingInstructionReload;
    try has(result.stdout[0..reloaded], before_reply);
    try has(result.stdout[reloaded + status.len ..], after_reply);
    try eql(shadowed, try ctx.read("agent/SYSTEM.md"));
    try eql(shadowed, try ctx.read("agent/APPEND_SYSTEM.md"));
    try expect((try ctx.sessionFiles()).len == 0);

    for ([_][]const []const u8{
        &.{ "--system-prompt", "--no-tools" },
        &.{ "--append-system-prompt", "-nt" },
        &.{ "--system-prompt", "---no-tools" },
        &.{ "--append-system-prompt", "---" },
    }) |flags| {
        const refused = try ctx.pi(flags, .{ .success = false });
        try has(refused.stderr, "MissingArg");
        try eql("", refused.stdout);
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

fn scopedSameNamePackageCommands(ctx: *Case) !void {
    const registered_name = "@local/scoped-twin";
    const personal_registry = "agent/packages.json";
    const project_registry = ".pi/packages.json";
    const personal_leaf = "scoped-personal/package.json";
    const project_leaf = "scoped-project/package.json";
    const valid_manifest = "{\"name\":\"" ++ registered_name ++ "\",\"pi\":{\"prompts\":[\"./prompts/picked.md\"]}}";
    const invalid_manifest = "{\"name\":\"" ++ registered_name ++ "\",\"pi\":false}";
    const fixture_files = [_]struct { path: []const u8, data: []const u8 }{
        .{ .path = personal_leaf, .data = valid_manifest },
        .{ .path = project_leaf, .data = valid_manifest },
        .{ .path = "scoped-personal/prompts/picked.md", .data = "Owned personal prompt." },
        .{ .path = "scoped-project/prompts/picked.md", .data = "Owned project prompt." },
    };
    try ctx.env.put("PI_OFFLINE", "1");
    for (fixture_files) |file| try ctx.write(file.path, file.data);

    const personal_root = try ctx.path("scoped-personal");
    const project_root = try ctx.path("scoped-project");
    const RegistryRow = struct { name: []const u8, path: []const u8 };
    const personal_before = try std.json.Stringify.valueAlloc(ctx.a, [_]RegistryRow{.{ .name = registered_name, .path = personal_root }}, .{ .whitespace = .indent_2 });
    const project_before = try std.json.Stringify.valueAlloc(ctx.a, [_]RegistryRow{.{ .name = registered_name, .path = project_root }}, .{ .whitespace = .indent_2 });
    try ctx.write(personal_registry, personal_before);
    try ctx.write(project_registry, project_before);

    const personal_row = try std.fmt.allocPrint(ctx.a, "{s}\t{s}\n", .{ registered_name, personal_root });
    const project_row = try std.fmt.allocPrint(ctx.a, "{s}\t{s}\n", .{ registered_name, project_root });
    try eql(personal_row, (try ctx.pi(&.{"list"}, .{ .mock = false })).stdout);
    try eql(project_row, (try ctx.pi(&.{ "list", "--local" }, .{ .mock = false })).stdout);

    // The other scope has the identical name but cannot validate its manifest.
    try ctx.write(personal_leaf, invalid_manifest);
    const validated = "Validated 1 local package(s). Their files are loaded directly; no downloads.\n";
    try eql(validated, (try ctx.pi(&.{ "update", "-l", registered_name }, .{ .mock = false })).stdout);
    const refused = try ctx.pi(&.{ "update", registered_name }, .{ .success = false, .mock = false });
    try expect(refused.term == .exited and refused.term.exited == 1);
    try eql("", refused.stdout);
    try eql("pi: BadPackageManifest", std.mem.trimEnd(u8, refused.stderr, "\r\n"));
    try eql(invalid_manifest, try ctx.read(personal_leaf));
    try eql(personal_before, try ctx.read(personal_registry));
    try eql(project_before, try ctx.read(project_registry));
    try ctx.write(personal_leaf, valid_manifest);

    try eql("Removed.\n", (try ctx.pi(&.{ "remove", "--local", registered_name }, .{ .mock = false })).stdout);
    try ctx.expectJson("[]", try ctx.parse(try ctx.read(project_registry)));
    try eql("(no packages)\n", (try ctx.pi(&.{ "list", "--local" }, .{ .mock = false })).stdout);
    try eql(personal_row, (try ctx.pi(&.{"list"}, .{ .mock = false })).stdout);
    try eql(validated, (try ctx.pi(&.{ "update", registered_name }, .{ .mock = false })).stdout);
    try eql(personal_before, try ctx.read(personal_registry));
    for (fixture_files) |file| try eql(file.data, try ctx.read(file.path));
}

fn registeredEmptyPiSkills(ctx: *Case) !void {
    const package_dir = "empty-pi-fixture";
    const package_name = "@local/empty-pi-fixture";
    const marker_name = "skill:empty-pi-ordinary";
    const denied_name = "skill:empty-pi-denied";
    const prompt_name = "empty-pi-prompt";
    const denied_prompt_name = "empty-pi-denied-prompt";
    const registry_path = ".pi/packages.json";
    const manifest_path = package_dir ++ "/package.json";
    const RegistryRow = struct {
        name: []const u8,
        path: []const u8,
        excluded_skills: []const []const u8,
        excluded_prompts: []const []const u8,
    };
    const registry = try std.json.Stringify.valueAlloc(ctx.a, [_]RegistryRow{.{
        .name = package_name,
        .path = try ctx.path(package_dir),
        .excluded_skills = &.{"skills/refused/SKILL.md"},
        .excluded_prompts = &.{"prompts/" ++ denied_prompt_name ++ ".md"},
    }}, .{});
    try ctx.write(
        package_dir ++ "/skills/ordinary/SKILL.md",
        "---\nname: empty-pi-ordinary\ndescription: Fictional conventional skill\n---\nFictional owned skill body",
    );
    try ctx.write(package_dir ++ "/skills/refused/SKILL.md", "\xff");
    try ctx.write(package_dir ++ "/prompts/" ++ prompt_name ++ ".md", "Fictional registered prompt $1");
    try ctx.write(package_dir ++ "/prompts/" ++ denied_prompt_name ++ ".md", "\xff");
    try ctx.write(registry_path, registry);
    try ctx.write(manifest_path, "{\"name\":\"" ++ package_name ++ "\",\"pi\":{}}");
    try ctx.env.put("PI_OFFLINE", "1");

    const base_args = [_][]const u8{
        "--no-session",
        "--no-tools",
        "--no-mcp",
        "--no-context-files",
        "--no-themes",
        "--system-prompt",
        "Fictional instructions.",
    };
    const requests = commands ++ "{\"type\":\"reload\"}\n" ++ commands;
    const owned = try ctx.rpc(requests, &(base_args ++ [_][]const u8{"--approve"}));
    try expect(owned.len == 3);
    try expect(try Case.truth(owned[1], "success"));
    const before = try field(try Case.data(owned[0]), "commands");
    const after = try field(try Case.data(owned[2]), "commands");
    try expect(Case.jsonEqual(before, after));
    const selected_rows = try ctx.pick(before.array.items, "name", marker_name);
    try expect(selected_rows.len == 1);
    try eql("project", try text(try field(selected_rows[0], "sourceInfo"), "scope"));
    try expect((try ctx.pick(before.array.items, "name", denied_name)).len == 0);
    const selected_prompts = try ctx.pick(before.array.items, "name", prompt_name);
    try expect(selected_prompts.len == 1);
    try eql("project", try text(try field(selected_prompts[0], "sourceInfo"), "scope"));
    try expect((try ctx.pick(before.array.items, "name", denied_prompt_name)).len == 0);

    const untrusted = try ctx.rpc(commands, &(base_args ++ [_][]const u8{"--no-approve"}));
    const untrusted_rows = (try field(try Case.data(untrusted[0]), "commands")).array.items;
    try expect((try ctx.pick(untrusted_rows, "name", marker_name)).len == 0);
    try expect((try ctx.pick(untrusted_rows, "name", prompt_name)).len == 0);
    const disabled = try ctx.rpc(commands, &(base_args ++ [_][]const u8{ "--approve", "--no-skills" }));
    const disabled_rows = (try field(try Case.data(disabled[0]), "commands")).array.items;
    try expect((try ctx.pick(disabled_rows, "name", marker_name)).len == 0);
    try expect((try ctx.pick(disabled_rows, "name", prompt_name)).len == 1);
    const prompts_disabled = try ctx.rpc(commands, &(base_args ++ [_][]const u8{ "--approve", "--no-prompt-templates" }));
    const prompts_disabled_rows = (try field(try Case.data(prompts_disabled[0]), "commands")).array.items;
    try expect((try ctx.pick(prompts_disabled_rows, "name", prompt_name)).len == 0);
    try expect((try ctx.pick(prompts_disabled_rows, "name", marker_name)).len == 1);

    const offline_receipt = "Fictional expanded prompt verified.";
    try ctx.answersValue(.{.{
        .content = offline_receipt,
        .expect = .{ .roles = &[_][]const u8{"user"}, .last_contains = "Fictional registered prompt from-argv" },
    }});
    const expanded = try ctx.pi(&(base_args ++ [_][]const u8{ "--approve", "--no-skills", "-p", "/" ++ prompt_name ++ " from-argv" }), .{});
    try has(expanded.stdout, offline_receipt);

    try ctx.write(manifest_path, "{\"name\":\"" ++ package_name ++ "\",\"pi\":{\"skills\":[]}}");
    const withheld = try ctx.rpc(requests, &(base_args ++ [_][]const u8{"--approve"}));
    try expect(withheld.len == 3);
    try expect(try Case.truth(withheld[1], "success"));
    const empty_before = try field(try Case.data(withheld[0]), "commands");
    const empty_after = try field(try Case.data(withheld[2]), "commands");
    try expect(Case.jsonEqual(empty_before, empty_after));
    try expect((try ctx.pick(empty_before.array.items, "name", marker_name)).len == 0);
    try expect((try ctx.pick(empty_before.array.items, "name", prompt_name)).len == 0);

    try ctx.write(manifest_path, "{\"name\":\"" ++ package_name ++ "\",\"pi\":{\"prompts\":[]}}");
    const empty_prompts = try ctx.rpc(requests, &(base_args ++ [_][]const u8{ "--approve", "--no-skills" }));
    try expect(empty_prompts.len == 3);
    try expect(try Case.truth(empty_prompts[1], "success"));
    const explicit_before = try field(try Case.data(empty_prompts[0]), "commands");
    const explicit_after = try field(try Case.data(empty_prompts[2]), "commands");
    try expect(Case.jsonEqual(explicit_before, explicit_after));
    try expect((try ctx.pick(explicit_before.array.items, "name", prompt_name)).len == 0);
    try eql(registry, try ctx.read(registry_path));
}

fn registeredEmptyPiPromptReloadExecution(ctx: *Case) !void {
    const builtin = @import("builtin");
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const terminal = if (builtin.os.tag == .windows) @import("windows_pty.zig") else @import("posix_pty.zig");

    const package_dir = "empty-pi-prompt-reload";
    const package_name = "@local/empty-pi-prompt-reload";
    const prompt_name = "empty-pi-reload";
    const prompt_path = package_dir ++ "/prompts/" ++ prompt_name ++ ".md";
    const manifest_path = package_dir ++ "/package.json";
    const registry_path = ".pi/packages.json";
    const archive = "owned-empty-pi-prompt-reload.jsonl";
    const start_prompt = "EMPTY-PI-START $1";
    const next_prompt = "EMPTY-PI-NEXT $1";
    const valid_manifest = "{\"name\":\"" ++ package_name ++ "\",\"pi\":{}}";
    const malformed_manifest = "{\"name\":\"" ++ package_name ++ "\",\"pi\":false}";
    const good_id = "owned-empty-pi-prompt-write";
    const bad_id = "owned-empty-pi-manifest-write";
    const good_ack = "Fictional registered prompt updated.";
    const bad_ack = "Fictional malformed package manifest written.";
    const good_receipt = try std.fmt.allocPrint(ctx.a, "Wrote {d} bytes to {s}", .{ next_prompt.len, prompt_path });
    const bad_receipt = try std.fmt.allocPrint(ctx.a, "Wrote {d} bytes to {s}", .{ malformed_manifest.len, manifest_path });
    const RegistryRow = struct { name: []const u8, path: []const u8 };
    const registry = try std.json.Stringify.valueAlloc(ctx.a, [_]RegistryRow{.{
        .name = package_name,
        .path = try ctx.path(package_dir),
    }}, .{});

    try ctx.env.put("PI_OFFLINE", "1");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write(prompt_path, start_prompt);
    try ctx.write(manifest_path, valid_manifest);
    try ctx.write(registry_path, registry);
    try ctx.answersValue(.{
        .{ .content = "Fictional registered prompt at startup." },
        .{ .tool_calls = .{.{ .id = good_id, .name = "write", .arguments = .{ .path = prompt_path, .content = next_prompt } }} },
        .{ .content = good_ack, .expect = .{ .streaming = false, .last_contains = good_receipt, .last_tool_call_id = good_id, .last_is_error = false } },
        .{ .content = "Fictional registered prompt after reload." },
        .{ .tool_calls = .{.{ .id = bad_id, .name = "write", .arguments = .{ .path = manifest_path, .content = malformed_manifest } }} },
        .{ .content = bad_ack, .expect = .{ .streaming = false, .last_contains = bad_receipt, .last_tool_call_id = bad_id, .last_is_error = false } },
        .{ .content = "Fictional registered prompt retained." },
    });
    const result = try terminal.run(ctx, .{
        .session = archive,
        .timeout_ms = 16000,
        .flags = &.{
            "--approve",   "--tools",  "write",                             "--no-skills",     "--no-context-files",
            "--no-themes", "--no-mcp", "--no-default-append-system-prompt", "--system-prompt", "Fictional instructions.",
        },
        .stages = &.{
            .{ .keys = "/" ++ prompt_name ++ " first\r" },
            .{ .wait_for = .prompt, .keys = "Update the fictional package prompt.\r" },
            .{ .wait_for = .{ .saw = good_ack }, .keys = "/reload\r" },
            .{ .wait_for = .prompt, .keys = "/" ++ prompt_name ++ " fresh\r" },
            .{ .wait_for = .prompt, .keys = "Break the fictional package manifest.\r" },
            .{ .wait_for = .{ .saw = bad_ack }, .keys = "/reload\r" },
            .{ .wait_for = .prompt, .keys = "/" ++ prompt_name ++ " retained\r" },
            .{ .wait_for = .prompt, .keys = "/quit\r" },
        },
    });
    try expect(result.term == .exited and result.term.exited == 0);
    const reloaded = "Reloaded: 0 context file(s), 0 skill(s), 1 template(s)";
    const success_at = std.mem.indexOf(u8, result.output, reloaded) orelse return error.MissingPackagePromptReload;
    try has(result.output[0..success_at], good_ack);
    try has(result.output[success_at..], bad_ack);
    try has(result.output[success_at..], "BadPackageManifest");
    try expect(std.mem.count(u8, result.output, reloaded) == 1);
    try not(result.output, "MockExhausted");
    try ctx.expectUsers(archive, &.{
        "EMPTY-PI-START first",
        "Update the fictional package prompt.",
        "EMPTY-PI-NEXT fresh",
        "Break the fictional package manifest.",
        "EMPTY-PI-NEXT retained",
    });
    try eql(malformed_manifest, try ctx.read(manifest_path));
    try eql(registry, try ctx.read(registry_path));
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

fn projectLocalUnregisterIdentity(ctx: *Case) !void {
    const local_registry = ".pi/packages.json";
    const personal_registry = "agent/packages.json";
    const custom_registry = "custom-profile/packages.json";
    const PackageRow = struct { name: []const u8, path: []const u8 };
    const Fixture = struct {
        fn refuse(case_ctx: *Case, argv: []const []const u8, diagnostic: []const u8) !void {
            const result = try case_ctx.pi(argv, .{ .mock = false, .success = false });
            try expect(result.term == .exited and result.term.exited == 1);
            try eql("", result.stdout);
            try eql(diagnostic, std.mem.trimEnd(u8, result.stderr, "\r\n"));
        }
        fn removed(case_ctx: *Case, argv: []const []const u8) !void {
            const result = try case_ctx.pi(argv, .{ .mock = false });
            try eql("Removed.\n", result.stdout);
            try eql("", result.stderr);
        }
    };
    const fixture_files = [_]struct { path: []const u8, data: []const u8 }{
        .{ .path = "owned-project/package.json", .data = "Fictional non-manifest project bytes." },
        .{ .path = "owned-project/keep.txt", .data = "Project package file stays." },
        .{ .path = "owned-neighbor/package.json", .data = "Fictional non-manifest neighbor bytes." },
        .{ .path = "owned-personal/package.json", .data = "Fictional non-manifest personal bytes." },
    };
    try ctx.env.put("PI_OFFLINE", "1");
    for (fixture_files) |file| try ctx.write(file.path, file.data);
    const primary: PackageRow = .{ .name = "@local/owned", .path = try ctx.path("owned-project") };
    const personal: PackageRow = .{ .name = primary.name, .path = try ctx.path("owned-personal") };
    const neighbor: PackageRow = .{ .name = "@local/neighbor", .path = try ctx.path("owned-neighbor") };
    const personal_before = try std.json.Stringify.valueAlloc(ctx.a, [_]PackageRow{personal}, .{});
    const local_before = try std.json.Stringify.valueAlloc(ctx.a, [_]PackageRow{ primary, neighbor }, .{});
    const custom_before = try std.json.Stringify.valueAlloc(ctx.a, [_]PackageRow{primary}, .{});
    try ctx.write(personal_registry, personal_before);
    try ctx.write(custom_registry, custom_before);
    for ([_][]const u8{ "remove", "uninstall" }) |command| {
        try ctx.write(local_registry, local_before);
        try Fixture.removed(ctx, &.{ command, "--local", "./owned-project" });
        try ctx.expectJson(try std.json.Stringify.valueAlloc(ctx.a, [_]PackageRow{neighbor}, .{}), try ctx.parse(try ctx.read(local_registry)));
        try eql(personal_before, try ctx.read(personal_registry));
    }

    // A literal registered name still wins before the portable relative fallback.
    const exact_name: PackageRow = .{ .name = "./owned-project", .path = neighbor.path };
    const priority_before = try std.json.Stringify.valueAlloc(ctx.a, [_]PackageRow{ primary, exact_name }, .{});
    try ctx.write(local_registry, priority_before);
    try Fixture.removed(ctx, &.{ "remove", "./owned-project", "-l" });
    try ctx.expectJson(try std.json.Stringify.valueAlloc(ctx.a, [_]PackageRow{primary}, .{}), try ctx.parse(try ctx.read(local_registry)));
    try Fixture.removed(ctx, &.{ "uninstall", "-l", "./owned-project" });
    try ctx.expectJson("[]", try ctx.parse(try ctx.read(local_registry)));

    const ambiguous = try std.json.Stringify.valueAlloc(ctx.a, [_]PackageRow{
        primary,
        .{ .name = primary.path, .path = neighbor.path },
    }, .{});
    try ctx.write(local_registry, ambiguous);
    for ([_][]const u8{ "remove", "uninstall" }) |command| {
        try Fixture.refuse(ctx, &.{ command, "-l", "./owned-project" }, "pi: AmbiguousPackageSelector");
        try Fixture.refuse(ctx, &.{ command, "--local", primary.path }, "pi: AmbiguousPackageSelector");
        try eql(ambiguous, try ctx.read(local_registry));
    }

    try ctx.write(local_registry, local_before);
    for ([_][]const u8{ "./", "././owned-project", "./../owned-project", ".\\owned-project", "path:./owned-project", "./owned-project/", "./unregistered" }) |selector| {
        try Fixture.refuse(ctx, &.{ "remove", "--local", selector }, "pi: PackageNotFound");
        try eql(local_before, try ctx.read(local_registry));
    }
    const custom = try ctx.path("custom-profile");
    const upstream_registry = "upstream-profile/packages.json";
    const default_registry = ".pi/agent/packages.json";
    try ctx.write(upstream_registry, personal_before);
    try ctx.write(default_registry, personal_before);
    // The harness owns both agent profiles and HOME/USERPROFILE. Existing
    // PI_AGENT_DIR must win even when the upstream spelling is also present.
    try ctx.env.put("PI_CODING_AGENT_DIR", try ctx.path("upstream-profile"));
    for ([_][]const u8{ "remove", "uninstall" }) |command| {
        try Fixture.refuse(ctx, &.{ command, "./owned-project" }, "pi: PackageNotFound");
        try Fixture.refuse(ctx, &.{ command, "--local", "./owned-personal" }, "pi: PackageNotFound");
        try Fixture.removed(ctx, &.{ command, "./owned-personal" });
        try ctx.expectJson("[]", try ctx.parse(try ctx.read(personal_registry)));
        try eql(personal_before, try ctx.read(upstream_registry));
        try eql(personal_before, try ctx.read(default_registry));
        try ctx.write(personal_registry, personal_before);
        try Fixture.refuse(ctx, &.{ "--agent-dir", custom, command, "--local", "./owned-project" }, "pi: PackageNotFound");
        try Fixture.refuse(ctx, &.{ "--agent-dir", custom, command, "./owned-project" }, "pi: PackageNotFound");
        try eql(local_before, try ctx.read(local_registry));
        try eql(personal_before, try ctx.read(personal_registry));
        try eql(custom_before, try ctx.read(custom_registry));
    }

    // Exercise the other upstream environment spelling and then the true
    // default home profile, each with the same registered fixture identity.
    try expect(ctx.env.orderedRemove("PI_AGENT_DIR"));
    for ([_][]const u8{ upstream_registry, default_registry }, 0..) |selected_registry, profile_index| {
        if (profile_index == 1) try expect(ctx.env.orderedRemove("PI_CODING_AGENT_DIR"));
        for ([_][]const u8{ "remove", "uninstall" }) |command| {
            try Fixture.refuse(ctx, &.{ command, "./owned-project" }, "pi: PackageNotFound");
            try Fixture.removed(ctx, &.{ command, "./owned-personal" });
            for ([_][]const u8{ personal_registry, upstream_registry, default_registry }) |registry| {
                if (Case.eql(registry, selected_registry))
                    try ctx.expectJson("[]", try ctx.parse(try ctx.read(registry)))
                else
                    try eql(personal_before, try ctx.read(registry));
            }
            try eql(local_before, try ctx.read(local_registry));
            try eql(custom_before, try ctx.read(custom_registry));
            try ctx.write(selected_registry, personal_before);
        }
    }
    try ctx.env.put("PI_AGENT_DIR", try ctx.path("agent"));

    for ([_][]const u8{ "remove", "uninstall" }) |command| {
        try ctx.write(personal_registry, priority_before);
        try Fixture.removed(ctx, &.{ command, "./owned-project" });
        try ctx.expectJson(try std.json.Stringify.valueAlloc(ctx.a, [_]PackageRow{primary}, .{}), try ctx.parse(try ctx.read(personal_registry)));
        try Fixture.removed(ctx, &.{ command, "./owned-project" });
        try ctx.expectJson("[]", try ctx.parse(try ctx.read(personal_registry)));

        try ctx.write(personal_registry, ambiguous);
        try Fixture.refuse(ctx, &.{ command, "./owned-project" }, "pi: AmbiguousPackageSelector");
        try Fixture.refuse(ctx, &.{ command, primary.path }, "pi: AmbiguousPackageSelector");
        try eql(ambiguous, try ctx.read(personal_registry));

        try ctx.write(personal_registry, personal_before);
        for ([_][]const u8{ "./", "././owned-personal", "./../owned-personal", ".\\owned-personal", "path:./owned-personal", "./owned-personal/", "./unregistered" }) |selector| {
            try Fixture.refuse(ctx, &.{ command, selector }, "pi: PackageNotFound");
            try eql(personal_before, try ctx.read(personal_registry));
        }
        try eql(local_before, try ctx.read(local_registry));
        try eql(custom_before, try ctx.read(custom_registry));
    }

    // A valid compact registry can fit the input limit while its rewritten
    // remaining rows exceed the old pretty serializer limit. This forces the
    // existing save refusal after successful selection, without a race or ACL.
    const cap = 1024 * 1024;
    var rows: [65]PackageRow = undefined;
    rows[0] = primary;
    for (rows[1..], 1..) |*row, i| {
        row.* = .{
            .name = try std.fmt.allocPrint(ctx.a, "rollback-neighbor-{d}", .{i}),
            .path = try ctx.path(try std.fmt.allocPrint(ctx.a, "rollback-owned-{d}", .{i})),
        };
    }
    const initial = try std.json.Stringify.valueAlloc(ctx.a, &rows, .{});
    try expect(initial.len < cap - 1);
    const padding = try ctx.a.alloc(u8, cap - 1 - initial.len + rows[1].name.len);
    @memset(padding, 'z');
    rows[1].name = padding;
    const near_cap = try std.json.Stringify.valueAlloc(ctx.a, &rows, .{});
    try expect(near_cap.len == cap - 1);
    const rewritten = try std.json.Stringify.valueAlloc(ctx.a, rows[1..], .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
    try expect(rewritten.len >= cap);
    try ctx.write(local_registry, near_cap);
    for ([_][]const u8{ "remove", "uninstall" }) |command| {
        try Fixture.refuse(ctx, &.{ command, "--local", "./owned-project" }, "pi: TooManyPackages");
        try eql(near_cap, try ctx.read(local_registry));
    }
    try ctx.write(personal_registry, near_cap);
    for ([_][]const u8{ "remove", "uninstall" }) |command| {
        try Fixture.refuse(ctx, &.{ command, "./owned-project" }, "pi: TooManyPackages");
        try eql(near_cap, try ctx.read(personal_registry));
        try eql(near_cap, try ctx.read(local_registry));
    }
    try ctx.write(personal_registry, personal_before);
    try eql(personal_before, try ctx.read(personal_registry));
    try eql(personal_before, try ctx.read(upstream_registry));
    try eql(personal_before, try ctx.read(default_registry));
    try eql(custom_before, try ctx.read(custom_registry));
    for (fixture_files) |file| try eql(file.data, try ctx.read(file.path));
}

fn nestedUnregisterIdentity(ctx: *Case) !void {
    const personal_registry = "agent/packages.json";
    const local_registry = ".pi/packages.json";
    const custom_registry = "nested-custom-profile/packages.json";
    const RegistryRow = struct { name: []const u8, path: []const u8 };
    const Fixture = struct {
        fn heldPath(case_ctx: *Case, portable: []const u8) ![]const u8 {
            var components: std.ArrayList([]const u8) = .empty;
            defer components.deinit(case_ctx.a);
            try components.append(case_ctx.a, case_ctx.root);
            var parts = std.mem.splitScalar(u8, portable, '/');
            while (parts.next()) |part| try components.append(case_ctx.a, part);
            return std.fs.path.join(case_ctx.a, components.items);
        }

        fn refuse(case_ctx: *Case, call_args: []const []const u8, diagnostic: []const u8) !void {
            const result = try case_ctx.pi(call_args, .{ .mock = false, .success = false });
            try expect(result.term == .exited and result.term.exited == 1);
            try eql("", result.stdout);
            try eql(diagnostic, std.mem.trimEnd(u8, result.stderr, "\r\n"));
        }

        fn rejected(case_ctx: *Case, local: bool, command: []const u8, operand: []const u8, diagnostic: []const u8) !void {
            const args: []const []const u8 = if (local) &.{ command, "--local", operand } else &.{ command, operand };
            try refuse(case_ctx, args, diagnostic);
        }

        fn removed(case_ctx: *Case, local: bool, command: []const u8, operand: []const u8) !void {
            const args: []const []const u8 = if (local) &.{ command, "--local", operand } else &.{ command, operand };
            const result = try case_ctx.pi(args, .{ .mock = false });
            try eql("Removed.\n", result.stdout);
            try eql("", result.stderr);
        }

        fn nearCap(case_ctx: *Case, primary: RegistryRow) ![]const u8 {
            const cap = 1024 * 1024;
            var rows: [65]RegistryRow = undefined;
            rows[0] = primary;
            for (rows[1..], 1..) |*row, index| {
                row.* = .{
                    .name = try std.fmt.allocPrint(case_ctx.a, "nested-rollback-{d}", .{index}),
                    .path = try case_ctx.path(try std.fmt.allocPrint(case_ctx.a, "nested-owned-{d}", .{index})),
                };
            }
            const initial = try std.json.Stringify.valueAlloc(case_ctx.a, &rows, .{});
            try expect(initial.len < cap - 1);
            const padding = try case_ctx.a.alloc(u8, cap - 1 - initial.len + rows[1].name.len);
            @memset(padding, 'z');
            rows[1].name = padding;
            const near_cap = try std.json.Stringify.valueAlloc(case_ctx.a, &rows, .{});
            try expect(near_cap.len == cap - 1);
            const rewritten = try std.json.Stringify.valueAlloc(case_ctx.a, rows[1..], .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
            try expect(rewritten.len >= cap);
            return near_cap;
        }
    };
    const fixture_files = [_]struct { path: []const u8, bytes: []const u8 }{
        .{ .path = "owned-folder/project-pkg/package.json", .bytes = "Fictional non-manifest project bytes." },
        .{ .path = "owned-folder/project-pkg/keep.txt", .bytes = "Project bytes stay." },
        .{ .path = "owned-folder/personal-pkg/package.json", .bytes = "Fictional non-manifest personal bytes." },
        .{ .path = "owned-folder/personal-pkg/keep.txt", .bytes = "Personal bytes stay." },
        .{ .path = "owned-folder/neighbor/package.json", .bytes = "Fictional non-manifest neighbor bytes." },
    };
    try ctx.env.put("PI_OFFLINE", "1");
    for (fixture_files) |file| try ctx.write(file.path, file.bytes);
    const project: RegistryRow = .{ .name = "@local/shared-nested", .path = try Fixture.heldPath(ctx, "owned-folder/project-pkg") };
    const personal: RegistryRow = .{ .name = project.name, .path = try Fixture.heldPath(ctx, "owned-folder/personal-pkg") };
    const neighbor: RegistryRow = .{ .name = "@local/neighbor", .path = try Fixture.heldPath(ctx, "owned-folder/neighbor") };
    const project_operand = "./owned-folder/project-pkg";
    const personal_operand = "./owned-folder/personal-pkg";
    const project_before = try std.json.Stringify.valueAlloc(ctx.a, [_]RegistryRow{ project, neighbor }, .{});
    const personal_before = try std.json.Stringify.valueAlloc(ctx.a, [_]RegistryRow{ personal, neighbor }, .{});
    const custom_before = try std.json.Stringify.valueAlloc(ctx.a, [_]RegistryRow{project}, .{});
    const neighbor_only = try std.json.Stringify.valueAlloc(ctx.a, [_]RegistryRow{neighbor}, .{});
    try ctx.write(custom_registry, custom_before);
    const long_segment: [96]u8 = @splat('q');
    const max_relative = try std.fmt.allocPrint(ctx.a, "{s}/{s}/{s}/{s}", .{ long_segment[0..], long_segment[0..], long_segment[0..], long_segment[0..93] });
    const long_relative = try std.fmt.allocPrint(ctx.a, "{s}q", .{max_relative});
    try expect(max_relative.len == 384 and long_relative.len == 385);
    const max_depth = "a/b/c/d/e/f/g/h";
    const long_depth = max_depth ++ "/i";
    // These additional rows are inert registered spellings. No directory for
    // them is created or read, so each limit checks the selector itself.
    const valid_bounds = [_]RegistryRow{
        .{ .name = "eight-components", .path = try Fixture.heldPath(ctx, max_depth) },
        .{ .name = "maximum-relative", .path = try Fixture.heldPath(ctx, max_relative) },
    };
    const invalid_bounds = [_]RegistryRow{
        .{ .name = "nine-components", .path = try Fixture.heldPath(ctx, long_depth) },
        .{ .name = "overlong-relative", .path = try Fixture.heldPath(ctx, long_relative) },
        .{ .name = "dot-pair", .path = try Fixture.heldPath(ctx, "owned-folder/with..dots") },
        .{ .name = "reserved-component", .path = try Fixture.heldPath(ctx, "owned-folder/con") },
    };
    const all_bounds = try std.json.Stringify.valueAlloc(ctx.a, try std.mem.concat(ctx.a, RegistryRow, &.{ &valid_bounds, &invalid_bounds }), .{});
    const invalid_only = try std.json.Stringify.valueAlloc(ctx.a, invalid_bounds, .{});
    const max_operand = try std.fmt.allocPrint(ctx.a, "./{s}", .{max_relative});
    const long_operand = try std.fmt.allocPrint(ctx.a, "./{s}", .{long_relative});
    const scopes = [_]struct {
        local: bool,
        selected: []const u8,
        other: []const u8,
        before: []const u8,
        other_before: []const u8,
        primary: RegistryRow,
        operand: []const u8,
        other_operand: []const u8,
    }{
        .{ .local = true, .selected = local_registry, .other = personal_registry, .before = project_before, .other_before = personal_before, .primary = project, .operand = project_operand, .other_operand = personal_operand },
        .{ .local = false, .selected = personal_registry, .other = local_registry, .before = personal_before, .other_before = project_before, .primary = personal, .operand = personal_operand, .other_operand = project_operand },
    };
    for (scopes) |scope| {
        try ctx.write(scope.other, scope.other_before);
        const priority = try std.json.Stringify.valueAlloc(ctx.a, [_]RegistryRow{ scope.primary, .{ .name = scope.operand, .path = neighbor.path } }, .{});
        const primary_only = try std.json.Stringify.valueAlloc(ctx.a, [_]RegistryRow{scope.primary}, .{});
        const ambiguous = try std.json.Stringify.valueAlloc(ctx.a, [_]RegistryRow{ scope.primary, .{ .name = scope.primary.path, .path = neighbor.path } }, .{});
        const near_cap = try Fixture.nearCap(ctx, scope.primary);
        const leaf = std.fs.path.basename(scope.primary.path);
        const dotted = try std.fmt.allocPrint(ctx.a, "./owned-folder/./{s}", .{leaf});
        const repeated = try std.fmt.allocPrint(ctx.a, "./owned-folder//{s}", .{leaf});
        const mixed = try std.fmt.allocPrint(ctx.a, "./owned-folder\\{s}", .{leaf});
        const trailing = try std.fmt.allocPrint(ctx.a, "{s}/", .{scope.operand});
        const native_alias = try std.fmt.allocPrint(ctx.a, "path:{s}", .{scope.operand});
        for ([_][]const u8{ "remove", "uninstall" }) |command| {
            try ctx.write(scope.selected, scope.before);
            try Fixture.rejected(ctx, scope.local, command, scope.other_operand, "pi: PackageNotFound");
            try Fixture.rejected(ctx, scope.local, "update", scope.operand, "pi: PackageNotFound");
            try eql(scope.before, try ctx.read(scope.selected));
            try Fixture.removed(ctx, scope.local, command, scope.operand);
            try ctx.expectJson(neighbor_only, try ctx.parse(try ctx.read(scope.selected)));
            try ctx.write(scope.selected, scope.before);
            try Fixture.removed(ctx, scope.local, command, scope.primary.path);
            try ctx.expectJson(neighbor_only, try ctx.parse(try ctx.read(scope.selected)));

            try ctx.write(scope.selected, priority);
            try Fixture.removed(ctx, scope.local, command, scope.operand);
            try ctx.expectJson(primary_only, try ctx.parse(try ctx.read(scope.selected)));
            try Fixture.removed(ctx, scope.local, command, scope.operand);
            try ctx.expectJson("[]", try ctx.parse(try ctx.read(scope.selected)));

            try ctx.write(scope.selected, ambiguous);
            try Fixture.rejected(ctx, scope.local, command, scope.operand, "pi: AmbiguousPackageSelector");
            try Fixture.rejected(ctx, scope.local, command, scope.primary.path, "pi: AmbiguousPackageSelector");
            try eql(ambiguous, try ctx.read(scope.selected));

            try ctx.write(scope.selected, scope.before);
            for ([_][]const u8{ dotted, repeated, mixed, trailing, native_alias, "./owned-folder/../neighbor", "./owned-folder/missing" }) |malformed| {
                try Fixture.rejected(ctx, scope.local, command, malformed, "pi: PackageNotFound");
                try eql(scope.before, try ctx.read(scope.selected));
            }
            try ctx.write(scope.selected, all_bounds);
            try Fixture.removed(ctx, scope.local, command, "./" ++ max_depth);
            try Fixture.removed(ctx, scope.local, command, max_operand);
            try ctx.expectJson(invalid_only, try ctx.parse(try ctx.read(scope.selected)));
            const held_invalid = try ctx.read(scope.selected);
            for ([_][]const u8{ "./" ++ long_depth, long_operand, "./owned-folder/with..dots", "./owned-folder/con" }) |malformed| {
                try Fixture.rejected(ctx, scope.local, command, malformed, "pi: PackageNotFound");
                try eql(held_invalid, try ctx.read(scope.selected));
            }

            try ctx.write(scope.selected, near_cap);
            try Fixture.rejected(ctx, scope.local, command, scope.operand, "pi: TooManyPackages");
            try eql(near_cap, try ctx.read(scope.selected));
            try eql(scope.other_before, try ctx.read(scope.other));
            try eql(custom_before, try ctx.read(custom_registry));
        }
        try ctx.write(scope.selected, scope.before);
    }
    const custom = try ctx.path("nested-custom-profile");
    for ([_][]const u8{ "remove", "uninstall" }) |command| {
        try Fixture.refuse(ctx, &.{ "--agent-dir", custom, command, project_operand }, "pi: PackageNotFound");
        try Fixture.refuse(ctx, &.{ "--agent-dir", custom, command, "--local", project_operand }, "pi: PackageNotFound");
    }
    try eql(project_before, try ctx.read(local_registry));
    try eql(personal_before, try ctx.read(personal_registry));
    try eql(custom_before, try ctx.read(custom_registry));
    for (fixture_files) |file| try eql(file.bytes, try ctx.read(file.path));
}

fn bareNestedUnregisterIdentity(ctx: *Case) !void {
    const project_registry = ".pi/packages.json";
    const personal_registry = "agent/packages.json";
    const explicit_registry = "bare-custom/packages.json";
    const RegistryRow = struct { name: []const u8, path: []const u8 };
    const Fixture = struct {
        fn invoke(case_ctx: *Case, argv: []const []const u8, diagnostic: ?[]const u8) !void {
            const outcome = try case_ctx.pi(argv, .{ .mock = false, .success = diagnostic == null });
            if (diagnostic) |failure| {
                try expect(outcome.term == .exited and outcome.term.exited == 1);
                try eql("", outcome.stdout);
                try eql(failure, std.mem.trimEnd(u8, outcome.stderr, "\r\n"));
            } else {
                try eql("Removed.\n", outcome.stdout);
                try eql("", outcome.stderr);
            }
        }
        fn selected(case_ctx: *Case, local: bool, command: []const u8, operand: []const u8, diagnostic: ?[]const u8) !void {
            const argv: []const []const u8 = if (local) &.{ command, "--local", operand } else &.{ command, operand };
            try invoke(case_ctx, argv, diagnostic);
        }
        fn nearCap(case_ctx: *Case, primary: RegistryRow) ![]const u8 {
            const cap = 1024 * 1024;
            var rows: [65]RegistryRow = undefined;
            rows[0] = primary;
            for (rows[1..], 1..) |*row, index| {
                row.* = .{
                    .name = try std.fmt.allocPrint(case_ctx.a, "bare-rollback-{d}", .{index}),
                    .path = try case_ctx.path(try std.fmt.allocPrint(case_ctx.a, "bare-inert-{d}", .{index})),
                };
            }
            const initial = try std.json.Stringify.valueAlloc(case_ctx.a, &rows, .{});
            try expect(initial.len < cap - 1);
            const padding = try case_ctx.a.alloc(u8, cap - 1 - initial.len + rows[1].name.len);
            @memset(padding, 'z');
            rows[1].name = padding;
            const near_cap = try std.json.Stringify.valueAlloc(case_ctx.a, &rows, .{});
            try expect(near_cap.len == cap - 1);
            const rewritten = try std.json.Stringify.valueAlloc(case_ctx.a, rows[1..], .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
            try expect(rewritten.len >= cap);
            return near_cap;
        }
    };
    const project_operand = "bare-folder/project-pkg";
    const personal_operand = "bare-folder/personal-pkg";
    const fixture_files = [_]struct { path: []const u8, bytes: []const u8 }{
        .{ .path = project_operand ++ "/package.json", .bytes = "Fictional non-manifest project bytes." },
        .{ .path = project_operand ++ "/keep.txt", .bytes = "Owned project file stays." },
        .{ .path = personal_operand ++ "/package.json", .bytes = "Fictional non-manifest personal bytes." },
        .{ .path = personal_operand ++ "/keep.txt", .bytes = "Owned personal file stays." },
        .{ .path = "bare-leaf/package.json", .bytes = "Owned single-component package stays." },
    };
    try ctx.env.put("PI_OFFLINE", "1");
    for (fixture_files) |file| try ctx.write(file.path, file.bytes);
    const project: RegistryRow = .{ .name = "@local/bare-shared", .path = try std.fs.path.join(ctx.a, &.{ ctx.root, "bare-folder", "project-pkg" }) };
    const personal: RegistryRow = .{ .name = project.name, .path = try std.fs.path.join(ctx.a, &.{ ctx.root, "bare-folder", "personal-pkg" }) };
    const neighbor: RegistryRow = .{ .name = "bare-neighbor-name", .path = try ctx.path("bare-leaf") };
    const project_before = try std.json.Stringify.valueAlloc(ctx.a, [_]RegistryRow{ project, neighbor }, .{});
    const personal_before = try std.json.Stringify.valueAlloc(ctx.a, [_]RegistryRow{ personal, neighbor }, .{});
    const neighbor_only = try std.json.Stringify.valueAlloc(ctx.a, [_]RegistryRow{neighbor}, .{});
    const explicit_before = try std.json.Stringify.valueAlloc(ctx.a, [_]RegistryRow{project}, .{});
    try ctx.write(explicit_registry, explicit_before);
    const explicit_dir = try ctx.path("bare-custom");
    const scopes = [_]struct {
        local: bool,
        registry: []const u8,
        other: []const u8,
        before: []const u8,
        other_before: []const u8,
        primary: RegistryRow,
        operand: []const u8,
        other_operand: []const u8,
    }{
        .{ .local = true, .registry = project_registry, .other = personal_registry, .before = project_before, .other_before = personal_before, .primary = project, .operand = project_operand, .other_operand = personal_operand },
        .{ .local = false, .registry = personal_registry, .other = project_registry, .before = personal_before, .other_before = project_before, .primary = personal, .operand = personal_operand, .other_operand = project_operand },
    };
    for (scopes) |scope| {
        try ctx.write(scope.other, scope.other_before);
        const priority = try std.json.Stringify.valueAlloc(ctx.a, [_]RegistryRow{ scope.primary, .{ .name = scope.operand, .path = neighbor.path } }, .{});
        const primary_only = try std.json.Stringify.valueAlloc(ctx.a, [_]RegistryRow{scope.primary}, .{});
        const ambiguous = try std.json.Stringify.valueAlloc(ctx.a, [_]RegistryRow{ scope.primary, .{ .name = scope.primary.path, .path = neighbor.path } }, .{});
        const invalid_rows = [_]RegistryRow{
            .{ .name = "bad-dot-pair", .path = try std.fs.path.join(ctx.a, &.{ ctx.root, "bare-folder", "with..dots" }) },
            .{ .name = "bad-reserved", .path = try std.fs.path.join(ctx.a, &.{ ctx.root, "bare-folder", "con" }) },
            .{ .name = "bad-depth", .path = try std.fs.path.join(ctx.a, &.{ ctx.root, "a", "b", "c", "d", "e", "f", "g", "h", "i" }) },
        };
        const held_invalid = try std.json.Stringify.valueAlloc(ctx.a, invalid_rows, .{});
        const near_cap = try Fixture.nearCap(ctx, scope.primary);
        const leaf = std.fs.path.basename(scope.primary.path);
        const dotted = try std.fmt.allocPrint(ctx.a, "bare-folder/./{s}", .{leaf});
        const repeated = try std.fmt.allocPrint(ctx.a, "bare-folder//{s}", .{leaf});
        const trailing = try std.fmt.allocPrint(ctx.a, "{s}/", .{scope.operand});
        const native_alias = try std.fmt.allocPrint(ctx.a, "path:{s}", .{scope.operand});
        for ([_][]const u8{ "remove", "uninstall" }) |command| {
            try ctx.write(scope.registry, scope.before);
            for ([_][]const u8{ scope.other_operand, "bare-leaf", dotted, repeated, trailing, native_alias, "bare-folder/../bare-leaf", "bare-folder/missing" }) |invalid| {
                try Fixture.selected(ctx, scope.local, command, invalid, "pi: PackageNotFound");
                try eql(scope.before, try ctx.read(scope.registry));
            }
            try Fixture.selected(ctx, scope.local, "update", scope.operand, "pi: PackageNotFound");
            try eql(scope.before, try ctx.read(scope.registry));
            try Fixture.selected(ctx, scope.local, command, scope.operand, null);
            try ctx.expectJson(neighbor_only, try ctx.parse(try ctx.read(scope.registry)));
            try Fixture.selected(ctx, scope.local, command, neighbor.name, null);
            try ctx.expectJson("[]", try ctx.parse(try ctx.read(scope.registry)));

            try ctx.write(scope.registry, priority);
            try Fixture.selected(ctx, scope.local, command, scope.operand, null);
            try ctx.expectJson(primary_only, try ctx.parse(try ctx.read(scope.registry)));
            try Fixture.selected(ctx, scope.local, command, scope.operand, null);
            try ctx.expectJson("[]", try ctx.parse(try ctx.read(scope.registry)));

            try ctx.write(scope.registry, ambiguous);
            try Fixture.selected(ctx, scope.local, command, scope.operand, "pi: AmbiguousPackageSelector");
            try eql(ambiguous, try ctx.read(scope.registry));

            try ctx.write(scope.registry, held_invalid);
            for ([_][]const u8{ "bare-folder/with..dots", "bare-folder/con", "a/b/c/d/e/f/g/h/i" }) |invalid| {
                try Fixture.selected(ctx, scope.local, command, invalid, "pi: PackageNotFound");
                try eql(held_invalid, try ctx.read(scope.registry));
            }

            try ctx.write(scope.registry, near_cap);
            try Fixture.selected(ctx, scope.local, command, scope.operand, "pi: TooManyPackages");
            try eql(near_cap, try ctx.read(scope.registry));
            try eql(scope.other_before, try ctx.read(scope.other));
            try eql(explicit_before, try ctx.read(explicit_registry));
        }
        try ctx.write(scope.registry, scope.before);
    }
    for ([_][]const u8{ "remove", "uninstall" }) |command| {
        try Fixture.invoke(ctx, &.{ "--agent-dir", explicit_dir, command, project_operand }, "pi: PackageNotFound");
        try Fixture.invoke(ctx, &.{ "--agent-dir", explicit_dir, command, "--local", project_operand }, "pi: PackageNotFound");
    }
    try eql(project_before, try ctx.read(project_registry));
    try eql(personal_before, try ctx.read(personal_registry));
    try eql(explicit_before, try ctx.read(explicit_registry));
    for (fixture_files) |file| try eql(file.bytes, try ctx.read(file.path));
}

fn uninstallLocalSource(ctx: *Case) !void {
    const shared_name = "@local/uninstall-scope";
    const personal_registry = "agent/packages.json";
    const project_registry = ".pi/packages.json";
    const manifest_bytes = "{\"name\":\"" ++ shared_name ++ "\",\"pi\":{\"prompts\":[\"./prompts/picked.md\"]}}";
    const fixture_files = [_]struct { path: []const u8, data: []const u8 }{
        .{ .path = "uninstall-personal/package.json", .data = manifest_bytes },
        .{ .path = "uninstall-personal/prompts/picked.md", .data = "Owned personal prompt." },
        .{ .path = "uninstall-project/package.json", .data = manifest_bytes },
        .{ .path = "uninstall-project/prompts/picked.md", .data = "Owned project prompt." },
    };
    try ctx.env.put("PI_OFFLINE", "1");
    for (fixture_files) |file| try ctx.write(file.path, file.data);

    const RegistryRow = struct { name: []const u8, path: []const u8 };
    const personal_row: RegistryRow = .{ .name = shared_name, .path = try ctx.path("uninstall-personal") };
    const project_row: RegistryRow = .{ .name = shared_name, .path = try ctx.path("uninstall-project") };
    const personal_before = try std.json.Stringify.valueAlloc(ctx.a, [_]RegistryRow{personal_row}, .{ .whitespace = .indent_2 });
    const project_before = try std.json.Stringify.valueAlloc(ctx.a, [_]RegistryRow{project_row}, .{ .whitespace = .indent_2 });
    try ctx.write(personal_registry, personal_before);
    try ctx.write(project_registry, project_before);

    const result = try ctx.pi(&.{ "uninstall", project_row.path, "--local" }, .{ .mock = false });
    try eql("Removed.\n", result.stdout);
    try eql("", result.stderr);
    try ctx.expectJson("[]", try ctx.parse(try ctx.read(project_registry)));
    try eql(personal_before, try ctx.read(personal_registry));
    for (fixture_files) |file| try eql(file.data, try ctx.read(file.path));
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

fn registeredEmptyPiPalettes(ctx: *Case) !void {
    const bundle = "owned-empty-palette";
    const registry = ".pi/packages.json";
    const Row = struct { name: []const u8, path: []const u8 };
    const encoded = try std.json.Stringify.valueAlloc(ctx.a, [_]Row{.{ .name = bundle, .path = try ctx.path(bundle) }}, .{});
    try ctx.write(registry, encoded);
    try ctx.write(bundle ++ "/package.json", "{\"name\":\"" ++ bundle ++ "\",\"pi\":{}}");
    try ctx.write(bundle ++ "/themes/ordinary.json", "{\"name\":\"native-empty-pi-choice\",\"colors\":{\"accent\":29}}");
    try ctx.write(bundle ++ "/themes/.hidden.json", "must not parse");
    try ctx.write(bundle ++ "/themes/nested/unavailable.json", "must not parse");
    try ctx.env.put("PI_OFFLINE", "1");
    try ctx.env.put("NO_COLOR", "1");
    const unexpected_answer = "Fictional provider answer that must not be used.";
    try ctx.answers(&.{unexpected_answer});
    const base = [_][]const u8{
        "-i",
        "--no-session",
        "--no-tools",
        "--no-mcp",
        "--no-skills",
        "--no-context-files",
        "--no-default-append-system-prompt",
        "--system-prompt",
        "Fictional system",
        "--use-theme",
        "native-empty-pi-choice",
    };
    const enabled = try std.mem.concat(ctx.a, []const u8, &.{ &base, &.{ "--approve", "--package-themes" } });
    const loaded = try ctx.pi(enabled, .{ .input = "/reload\n/quit\n" });
    try has(loaded.stdout, "Reloaded: 0 context file(s), 0 skill(s), 0 template(s)");
    try not(loaded.stderr, "UnknownTheme");
    try not(loaded.stdout, unexpected_answer);
    try not(loaded.stderr, unexpected_answer);

    // A Markdown-only project member list is inert without its separate opt-in.
    try ctx.write(".pi/settings.json", "{\"packages\":[{\"source\":\"./" ++ bundle ++ "\",\"prompts\":[]}]}");
    const inactive = try ctx.pi(enabled, .{ .input = "/reload\n/quit\n" });
    try has(inactive.stdout, "Reloaded: 0 context file(s), 0 skill(s), 0 template(s)");
    try not(inactive.stderr, "UnknownTheme");
    try not(inactive.stdout, unexpected_answer);
    try not(inactive.stderr, unexpected_answer);
    const both = try std.mem.concat(ctx.a, []const u8, &.{ enabled, &.{"--project-package-member-filters"} });
    const withheld = try ctx.pi(both, .{ .input = "/quit\n", .success = false });
    try has(withheld.stderr, "UnknownTheme");
    try not(withheld.stdout, unexpected_answer);
    try not(withheld.stderr, unexpected_answer);
    try ctx.write(".pi/settings.json", "{}");

    for ([_][]const []const u8{
        &.{"--approve"},
        &.{ "--no-approve", "--package-themes" },
    }) |flags| {
        const args = try std.mem.concat(ctx.a, []const u8, &.{ &base, flags });
        const denied = try ctx.pi(args, .{ .input = "/quit\n", .success = false });
        try has(denied.stderr, "UnknownTheme");
        try not(denied.stdout, unexpected_answer);
    }
    try ctx.write(bundle ++ "/themes/.fdignore", "*");
    const ignored = try ctx.pi(enabled, .{ .input = "/quit\n", .success = false });
    try has(ignored.stderr, "UnknownTheme");
    try not(ignored.stdout, unexpected_answer);
    try eql(encoded, try ctx.read(registry));
    try expect((try ctx.sessionFiles()).len == 0);
}

fn projectPackagePaletteOptIns(ctx: *Case) !void {
    const bundle = "project-palette-gate";
    const registry = ".pi/packages.json";
    const RegistryRow = struct { name: []const u8, path: []const u8 };
    const rows = [_]RegistryRow{.{
        .name = "project-palette-gate-fixture",
        .path = try ctx.path(bundle),
    }};
    const registered = try std.json.Stringify.valueAlloc(ctx.a, rows, .{});
    try ctx.write(registry, registered);
    try ctx.write(".pi/settings.json", "{\"packages\":[{\"source\":\"./" ++ bundle ++ "\",\"themes\":[\"palettes/allowed.json\"]}]}");
    try ctx.write(
        bundle ++ "/package.json",
        "{\"name\":\"project-palette-gate-fixture\",\"pi\":{\"prompts\":[\"prompts/palette-markdown.md\"],\"themes\":[\"palettes/allowed.json\",\"palettes/withheld.json\"]}}",
    );
    try ctx.write(bundle ++ "/prompts/palette-markdown.md", "Fictional Markdown remains available");
    try ctx.write(bundle ++ "/palettes/allowed.json", "{\"name\":\"palette-gate-allowed\",\"colors\":{\"accent\":27}}");
    try ctx.write(bundle ++ "/palettes/withheld.json", "{\"name\":\"palette-gate-withheld\",\"colors\":{\"accent\":47}}");
    try ctx.env.put("PI_OFFLINE", "1");
    try ctx.env.put("NO_COLOR", "1");
    const unexpected_answer = "Fictional provider answer that must not be used.";
    try ctx.answers(&.{unexpected_answer});

    const base = [_][]const u8{
        "-i",
        "--no-session",
        "--no-tools",
        "--no-mcp",
        "--no-skills",
        "--no-context-files",
        "--no-default-append-system-prompt",
        "--system-prompt",
        "Fictional system",
    };
    const ordinary_prompt = "/palette-markdown [project] Fictional Markdown remains available";
    const both = [_][]const u8{ "--approve", "--package-themes", "--project-package-member-filters" };
    const allowed = try std.mem.concat(ctx.a, []const u8, &.{ &base, &both, &.{ "--use-theme", "palette-gate-allowed" } });
    const kept = try ctx.pi(allowed, .{ .input = "/commands\n/reload\n/commands\n/quit\n" });
    const reloaded = "Reloaded: 0 context file(s), 0 skill(s), 1 template(s)";
    var phases = std.mem.splitSequence(u8, kept.stdout, reloaded);
    try has(phases.next() orelse return error.MissingProjectPaletteStartup, ordinary_prompt);
    try has(phases.next() orelse return error.MissingProjectPaletteReload, ordinary_prompt);
    try expect(phases.next() == null);
    try not(kept.stdout, unexpected_answer);
    try not(kept.stderr, unexpected_answer);

    const palette_only = try std.mem.concat(ctx.a, []const u8, &.{
        &base, &.{ "--approve", "--package-themes", "--use-theme", "palette-gate-withheld" },
    });
    const unaffected = try ctx.pi(palette_only, .{ .input = "/commands\n/quit\n" });
    try has(unaffected.stdout, ordinary_prompt);
    try not(unaffected.stdout, unexpected_answer);

    for ([_]struct { flags: []const []const u8, theme: []const u8, reason: []const u8 }{
        .{ .flags = &both, .theme = "palette-gate-withheld", .reason = "UnknownTheme" },
        .{ .flags = &.{ "--approve", "--project-package-member-filters" }, .theme = "palette-gate-allowed", .reason = "UnsupportedProjectPackageMemberField" },
        .{ .flags = &.{ "--approve", "--package-themes", "--project-package-member-filters", "--no-themes" }, .theme = "palette-gate-allowed", .reason = "UnsupportedProjectPackageMemberField" },
        .{ .flags = &.{ "--no-approve", "--package-themes", "--project-package-member-filters" }, .theme = "palette-gate-allowed", .reason = "UnknownTheme" },
    }) |trial| {
        const args = try std.mem.concat(ctx.a, []const u8, &.{ &base, trial.flags, &.{ "--use-theme", trial.theme } });
        const refused = try ctx.pi(args, .{ .input = "/quit\n", .success = false });
        try has(refused.stderr, trial.reason);
        try not(refused.stdout, unexpected_answer);
        try not(refused.stderr, unexpected_answer);
    }
    try eql(registered, try ctx.read(registry));
    try expect((try ctx.sessionFiles()).len == 0);
}

fn projectPlainPackageOptIns(ctx: *Case) !void {
    const bundle = "plain-project-native";
    const held = ".pi/" ++ bundle;
    const legacy = bundle;
    const other = ".pi/plain-project-other";
    const registry = ".pi/packages.json";
    const policy = ".pi/settings.json";
    const selected = "{\"packages\":[\"./" ++ bundle ++ "\"]}";
    const RegistryRow = struct { name: []const u8, path: []const u8 };
    const held_row: RegistryRow = .{ .name = "plain-native-held", .path = try ctx.path(".pi" ++ std.fs.path.sep_str ++ bundle) };
    const legacy_row: RegistryRow = .{ .name = "plain-native-legacy", .path = try ctx.path(legacy) };
    const other_row: RegistryRow = .{ .name = "plain-native-other", .path = try ctx.path(".pi" ++ std.fs.path.sep_str ++ "plain-project-other") };
    for ([_]struct { root: []const u8, row: RegistryRow, prompt: []const u8 }{
        .{ .root = held, .row = held_row, .prompt = "plain-held" },
        .{ .root = legacy, .row = legacy_row, .prompt = "plain-legacy" },
    }) |entry| {
        const manifest = try std.fmt.allocPrint(ctx.a, "{{\"name\":\"{s}\",\"pi\":{{}}}}", .{entry.row.name});
        try ctx.write(try std.fmt.allocPrint(ctx.a, "{s}/package.json", .{entry.root}), manifest);
        try ctx.write(try std.fmt.allocPrint(ctx.a, "{s}/prompts/{s}.md", .{ entry.root, entry.prompt }), "A fictional registered plain prompt.");
        try ctx.write(try std.fmt.allocPrint(ctx.a, "{s}/themes/native.json", .{entry.root}), "{\"name\":\"plain-native-color\",\"colors\":{\"accent\":27}}");
    }
    try ctx.write(other ++ "/package.json", "{\"name\":\"plain-native-other\",\"pi\":{\"prompts\":[\"prompts/plain-other.md\"]}}");
    try ctx.write(other ++ "/prompts/plain-other.md", "Fictional unrelated registered prompt.");
    try ctx.write(policy, selected);

    try ctx.env.put("PI_OFFLINE", "1");
    try ctx.env.put("NO_COLOR", "1");
    const unexpected_answer = "Fictional provider answer not used by resource commands.";
    try ctx.answers(&.{unexpected_answer});
    const base = [_][]const u8{
        "-i",
        "--no-session",
        "--no-tools",
        "--no-mcp",
        "--no-skills",
        "--no-context-files",
        "--no-default-append-system-prompt",
        "--system-prompt",
        "Fictional system",
    };
    const both = try std.mem.concat(ctx.a, []const u8, &.{ &base, &.{ "--approve", "--package-themes", "--project-package-member-filters" } });
    const selected_theme = try std.mem.concat(ctx.a, []const u8, &.{ both, &.{ "--use-theme", "plain-native-color" } });
    for ([_]struct { row: RegistryRow, present: []const u8, absent: []const u8 }{
        .{ .row = held_row, .present = "/plain-held", .absent = "/plain-legacy" },
        .{ .row = legacy_row, .present = "/plain-legacy", .absent = "/plain-held" },
    }) |entry| {
        const raw = try std.json.Stringify.valueAlloc(ctx.a, [_]RegistryRow{ entry.row, other_row }, .{});
        try ctx.write(registry, raw);
        const loaded = try ctx.pi(selected_theme, .{ .input = "/commands\n/reload\n/commands\n/quit\n" });
        var phases = std.mem.splitSequence(u8, loaded.stdout, "Reloaded: 0 context file(s), 0 skill(s), 2 template(s)");
        for (0..2) |_| {
            const phase = phases.next() orelse return error.MissingPlainProjectReload;
            try has(phase, entry.present);
            try has(phase, "/plain-other");
            try not(phase, entry.absent);
        }
        try expect(phases.next() == null);
        try not(loaded.stdout, unexpected_answer);
        try not(loaded.stderr, unexpected_answer);
        try eql(raw, try ctx.read(registry));
    }

    const legacy_key = try std.fmt.allocPrint(ctx.a, "path:{s}", .{legacy_row.path});
    const typed = try std.json.Stringify.valueAlloc(ctx.a, .{ .source = legacy_key, .prompts = [_][]const u8{} }, .{});
    const mixed = try std.fmt.allocPrint(ctx.a, "{{\"packages\":[\"./{s}\",{s}]}}", .{ bundle, typed });
    const reverse = try std.fmt.allocPrint(ctx.a, "{{\"packages\":[{s},\"./{s}\"]}}", .{ typed, bundle });
    for ([_]struct { rows: []const RegistryRow, raw: []const u8, reason: []const u8 }{
        .{ .rows = &.{ held_row, legacy_row }, .raw = selected, .reason = "AmbiguousProjectPackageMemberSource" },
        .{ .rows = &.{ legacy_row, held_row }, .raw = selected, .reason = "AmbiguousProjectPackageMemberSource" },
        .{ .rows = &.{legacy_row}, .raw = mixed, .reason = "DuplicateProjectPackageMemberSource" },
        .{ .rows = &.{legacy_row}, .raw = reverse, .reason = "DuplicateProjectPackageMemberSource" },
        .{ .rows = &.{other_row}, .raw = selected, .reason = "UnregisteredProjectPackageMemberSource" },
    }) |trial| {
        const raw = try std.json.Stringify.valueAlloc(ctx.a, trial.rows, .{});
        try ctx.write(registry, raw);
        try ctx.write(policy, trial.raw);
        const refused = try ctx.pi(both, .{ .input = "/quit\n", .success = false });
        try has(refused.stderr, trial.reason);
        try not(refused.stdout, unexpected_answer);
        try not(refused.stderr, unexpected_answer);
        try eql(raw, try ctx.read(registry));
    }

    // Exact typed path disambiguation and its empty list are unchanged.
    const ambiguous_rows = try std.json.Stringify.valueAlloc(ctx.a, [_]RegistryRow{ held_row, legacy_row, other_row }, .{});
    try ctx.write(registry, ambiguous_rows);
    try ctx.write(policy, try std.fmt.allocPrint(ctx.a, "{{\"packages\":[{s}]}}", .{typed}));
    const disambiguated = try ctx.pi(selected_theme, .{ .input = "/commands\n/reload\n/commands\n/quit\n" });
    try has(disambiguated.stdout, "/plain-held");
    try has(disambiguated.stdout, "/plain-other");
    try not(disambiguated.stdout, "/plain-legacy");
    try not(disambiguated.stdout, unexpected_answer);

    try ctx.write(policy, selected);
    const untrusted_args = try std.mem.concat(ctx.a, []const u8, &.{ &base, &.{ "--no-approve", "--package-themes", "--project-package-member-filters" } });
    const untrusted = try ctx.pi(untrusted_args, .{ .input = "/commands\n/reload\n/commands\n/quit\n" });
    try not(untrusted.stdout, "/plain-held");
    try not(untrusted.stdout, "/plain-legacy");
    try not(untrusted.stdout, "/plain-other");
    const inactive_args = try std.mem.concat(ctx.a, []const u8, &.{ &base, &.{ "--approve", "--package-themes" } });
    const inactive = try ctx.pi(inactive_args, .{ .input = "/commands\n/reload\n/commands\n/quit\n" });
    try has(inactive.stdout, "/plain-held");
    try has(inactive.stdout, "/plain-legacy");
    const disabled_args = try std.mem.concat(ctx.a, []const u8, &.{ &base, &.{ "--approve", "--project-package-member-filters", "--no-prompt-templates", "--no-themes" } });
    const disabled = try ctx.pi(disabled_args, .{ .input = "/commands\n/reload\n/commands\n/quit\n" });
    try not(disabled.stdout, "/plain-held");
    try not(disabled.stdout, "/plain-legacy");
    try not(disabled.stdout, unexpected_answer);
    try eql(ambiguous_rows, try ctx.read(registry));
    try expect((try ctx.sessionFiles()).len == 0);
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

fn configureResourceAlias(ctx: *Case) !void {
    const pkg = "@local/portable-alias";
    const local = ".pi/packages.json";
    const personal = "agent/packages.json";
    const leaf = "alias-fixture/package.json";
    const chosen = "alias-fixture/prompts/selected.md";
    const expected_manifest = "{\"name\":\"" ++ pkg ++ "\",\"pi\":{\"prompts\":[\"./prompts/selected.md\",\"./prompts/*.md\"]}}";
    try ctx.write(leaf, expected_manifest);
    try ctx.write(chosen, "ordinary selected body");
    try ctx.write("alias-fixture/prompts/glob-only.md", "ordinary but not an exact declaration");

    const Row = struct { name: []const u8, path: []const u8 };
    const row: Row = .{ .name = pkg, .path = try ctx.path("alias-fixture") };
    const personal_row: Row = .{ .name = pkg, .path = try ctx.path("unused-personal-alias-fixture") };
    const baseline = try std.json.Stringify.valueAlloc(ctx.a, [_]Row{row}, .{ .whitespace = .indent_2 });
    const other = try std.json.Stringify.valueAlloc(ctx.a, [_]Row{personal_row}, .{ .whitespace = .indent_2 });
    try ctx.write(local, baseline);
    try ctx.write(personal, other);

    const disabled = try ctx.pi(&.{ "config", "-l", pkg, "--disable", "prompts", "--resource", "./prompts/selected.md" }, .{ .mock = false });
    try has(disabled.stdout, "prompts prompts/selected.md disabled");
    const stored = try ctx.read(local);
    const rows = try ctx.parse(stored);
    const entries = (try field(rows.array.items[0], "excluded_prompts")).array.items;
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try eql("prompts/selected.md", entries[0].string);
    const no_op = try ctx.pi(&.{ "config", "-l", pkg, "--disable", "prompts", "--resource", "prompts/selected.md" }, .{ .mock = false });
    try has(no_op.stdout, "already disabled");
    try eql(stored, try ctx.read(local));

    const unmatched = try ctx.pi(&.{ "config", "-l", pkg, "--enable", "prompts", "--resource", "./prompts/glob-only.md" }, .{ .success = false, .mock = false });
    try has(unmatched.stderr, "PackageResourceNotDeclared");
    const unsafe = try ctx.pi(&.{ "config", "-l", pkg, "--enable", "prompts", "--resource", "./../selected.md" }, .{ .success = false, .mock = false });
    try has(unsafe.stderr, "InvalidPackageResourcePath");
    try eql(stored, try ctx.read(local));
    const enabled = try ctx.pi(&.{ "config", "-l", pkg, "--enable", "prompts", "--resource", "./prompts/selected.md" }, .{ .mock = false });
    try has(enabled.stdout, "prompts prompts/selected.md enabled");
    try eql(baseline, try ctx.read(local));

    const ambiguous = try std.json.Stringify.valueAlloc(ctx.a, [_]Row{ row, row }, .{ .whitespace = .indent_2 });
    try ctx.write(local, ambiguous);
    const refused = try ctx.pi(&.{ "config", "-l", pkg, "--disable", "prompts", "--resource", "./prompts/selected.md" }, .{ .success = false, .mock = false });
    try has(refused.stderr, "DuplicatePackage");
    try eql(ambiguous, try ctx.read(local));
    try eql(other, try ctx.read(personal));
    try eql(expected_manifest, try ctx.read(leaf));
    try eql("ordinary selected body", try ctx.read(chosen));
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

fn updatePackageDirectSource(ctx: *Case) !void {
    const personal_name = "@local/direct-update-personal";
    const project_name = "@local/direct-update-project";
    const user_file = "agent/packages.json";
    const project_file = ".pi/packages.json";
    const user_manifest = "{\"name\":\"" ++ personal_name ++ "\",\"pi\":{\"prompts\":[\"./prompts/picked.md\"]}}";
    const project_manifest = "{\"name\":\"" ++ project_name ++ "\",\"pi\":{\"prompts\":[\"./prompts/picked.md\"]}}";
    const invalid_manifest = "{\"name\":\"unused-fixture\",\"pi\":false}";
    try ctx.env.put("PI_OFFLINE", "1");
    try ctx.write("ordinary/package.json", user_manifest);
    try ctx.write("ordinary/prompts/picked.md", "Owned personal prompt.");
    try ctx.write("local-ordinary/package.json", project_manifest);
    try ctx.write("local-ordinary/prompts/picked.md", "Owned project prompt.");
    try ctx.write("unregistered/package.json", invalid_manifest);

    const Fixture = struct {
        fn refuse(case_ctx: *Case, call_args: []const []const u8, diagnostic: []const u8) !void {
            const rejected = try case_ctx.pi(call_args, .{ .success = false, .mock = false });
            try expect(rejected.term == .exited and rejected.term.exited == 1);
            try eql("", rejected.stdout);
            try eql(diagnostic, std.mem.trimEnd(u8, rejected.stderr, "\r\n"));
        }
    };
    const RegistryRow = struct { name: []const u8, path: []const u8 };
    const personal_row: RegistryRow = .{ .name = personal_name, .path = try ctx.path("ordinary") };
    const project_row: RegistryRow = .{ .name = project_name, .path = try ctx.path("local-ordinary") };
    const unused_path = try ctx.path("unregistered");
    const personal_before = try std.json.Stringify.valueAlloc(ctx.a, [_]RegistryRow{personal_row}, .{});
    const project_before = try std.json.Stringify.valueAlloc(ctx.a, [_]RegistryRow{project_row}, .{});
    try ctx.write(user_file, personal_before);
    try ctx.write(project_file, project_before);

    const validated = "Validated 1 local package(s). Their files are loaded directly; no downloads.\n";
    for ([_][]const u8{ personal_name, personal_row.path, "./ordinary" }) |source_arg| {
        try eql(validated, (try ctx.pi(&.{ "update", source_arg }, .{ .mock = false })).stdout);
    }
    try eql(validated, (try ctx.pi(&.{ "update", "--local", "./local-ordinary" }, .{ .mock = false })).stdout);
    try Fixture.refuse(ctx, &.{ "update", "--local", "./ordinary" }, "pi: PackageNotFound");
    for ([_][]const u8{ "./local-ordinary", "./unregistered", "././ordinary", "./../ordinary", ".\\ordinary", "path:./ordinary", "./ordinary/" }) |source_arg| {
        try Fixture.refuse(ctx, &.{ "update", source_arg }, "pi: PackageNotFound");
    }
    try eql(personal_before, try ctx.read(user_file));
    try eql(project_before, try ctx.read(project_file));

    const ambiguous = try std.json.Stringify.valueAlloc(ctx.a, [_]RegistryRow{
        personal_row,
        .{ .name = personal_row.path, .path = unused_path },
    }, .{});
    try ctx.write(user_file, ambiguous);
    try Fixture.refuse(ctx, &.{ "update", personal_row.path }, "pi: AmbiguousPackageSelector");
    try Fixture.refuse(ctx, &.{ "update", "./ordinary" }, "pi: AmbiguousPackageSelector");
    try eql(ambiguous, try ctx.read(user_file));

    // A raw exact registered name still wins, even if the alternate path has
    // a valid manifest. Only the old name's malformed manifest can fail here.
    const exact_name = try std.json.Stringify.valueAlloc(ctx.a, [_]RegistryRow{
        personal_row,
        .{ .name = "./ordinary", .path = unused_path },
    }, .{});
    try ctx.write(user_file, exact_name);
    try Fixture.refuse(ctx, &.{ "update", "./ordinary" }, "pi: BadPackageManifest");
    try eql(exact_name, try ctx.read(user_file));
    try eql(project_before, try ctx.read(project_file));
    try eql(user_manifest, try ctx.read("ordinary/package.json"));
    try eql(project_manifest, try ctx.read("local-ordinary/package.json"));
    try eql(invalid_manifest, try ctx.read("unregistered/package.json"));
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

fn explicitMarkdownCollisions(ctx: *Case) !void {
    const t = std.testing;
    try ctx.env.put("PI_OFFLINE", "1");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.answers(&.{});

    const collision_settings_json = "{\"skills\":[\"chosen/skills/configured-collision.md\",\"chosen/skills/configured-neighbor.md\"]," ++
        "\"prompts\":[\"chosen/prompts/configured-collision.md\",\"chosen/prompts/configured-neighbor.md\"]}";
    const manifest = "{\"name\":\"collision-fixture\",\"pi\":{\"skills\":[\"skills/registered-collision.md\",\"skills/registered-neighbor.md\"]," ++
        "\"prompts\":[\"prompts/registered-collision.md\",\"prompts/registered-neighbor.md\"]}}";
    const RegistryRow = struct { name: []const u8, path: []const u8 };
    const registry = try std.json.Stringify.valueAlloc(ctx.a, [_]RegistryRow{.{
        .name = "collision-fixture",
        .path = try ctx.path("collision-package"),
    }}, .{});
    try ctx.write("agent/settings.json", collision_settings_json);
    try ctx.write(".pi/packages.json", registry);
    try ctx.write("collision-package/package.json", manifest);

    const Fixture = struct {
        const Kind = enum { skill, prompt };

        fn write(ctx_ref: *Case, root: []const u8, name: []const u8, kind: Kind, description: []const u8) !void {
            const category = if (kind == .skill) "skills" else "prompts";
            const path = try std.fmt.allocPrint(ctx_ref.a, "{s}/{s}/{s}.md", .{ root, category, name });
            const body = if (kind == .skill)
                try std.fmt.allocPrint(ctx_ref.a, "---\nname: {s}\ndescription: {s} skill\n---\nFictional skill.\n", .{ name, description })
            else
                try std.fmt.allocPrint(ctx_ref.a, "---\ndescription: {s} prompt\n---\nFictional prompt.\n", .{description});
            try ctx_ref.write(path, body);
        }

        fn expectRow(ctx_ref: *Case, raw: []const u8, name: []const u8, kind: Kind, scope: ?[]const u8, description: []const u8) !void {
            const prefix = try std.fmt.allocPrint(ctx_ref.a, "/{s}{s} [", .{ if (kind == .skill) "skill:" else "", name });
            const expected: ?[]const u8 = if (scope) |s|
                try std.fmt.allocPrint(ctx_ref.a, "{s}{s}] {s} {s}", .{ prefix, s, description, @tagName(kind) })
            else
                null;
            var found: usize = 0;
            var lines = std.mem.splitScalar(u8, raw, '\n');
            while (lines.next()) |line| {
                const start = std.mem.indexOf(u8, line, prefix) orelse continue;
                const plain = std.mem.trimEnd(u8, line[start..], "\r");
                try eql(expected orelse return error.UnexpectedCollisionCommand, plain);
                found += 1;
            }
            try t.expectEqual(@as(usize, @intFromBool(expected != null)), found);
        }
    };

    const pairs = [_]struct { name: []const u8, root: []const u8, scope: []const u8, ambient: []const u8, temporary: []const u8 }{
        .{
            .name = "configured-collision",
            .root = "agent/chosen",
            .scope = "user",
            .ambient = "Configured collision",
            .temporary = "Temporary configured challenger",
        },
        .{
            .name = "registered-collision",
            .root = "collision-package",
            .scope = "project",
            .ambient = "Registered collision",
            .temporary = "Temporary registered challenger",
        },
    };
    for (pairs) |pair| {
        for ([_]Fixture.Kind{ .skill, .prompt }) |kind| {
            try Fixture.write(ctx, pair.root, pair.name, kind, pair.ambient);
            try Fixture.write(ctx, "temporary-markdown", pair.name, kind, pair.temporary);
        }
    }
    for ([_]Fixture.Kind{ .skill, .prompt }) |kind| {
        try Fixture.write(ctx, "agent/chosen", "configured-neighbor", kind, "Configured neighbor");
        try Fixture.write(ctx, "collision-package", "registered-neighbor", kind, "Registered neighbor");
    }

    const base = [_][]const u8{
        "-i",
        "--no-session",
        "--approve",
        "--no-tools",
        "--no-context-files",
        "--no-themes",
        "--no-mcp",
        "--no-default-append-system-prompt",
        "--system-prompt",
        "Fictional system",
    };
    const literals = [_][]const u8{
        "--skill",
        "./temporary-markdown/skills/configured-collision.md",
        "--skill",
        "./temporary-markdown/skills/registered-collision.md",
        "--prompt-template",
        "./temporary-markdown/prompts/configured-collision.md",
        "--prompt-template",
        "./temporary-markdown/prompts/registered-collision.md",
    };
    const trials = [_]struct { flags: []const []const u8, explicit: bool, skills: bool, prompts: bool }{
        .{ .flags = &.{}, .explicit = false, .skills = true, .prompts = true },
        .{ .flags = &.{}, .explicit = true, .skills = true, .prompts = true },
        .{ .flags = &.{"--no-skills"}, .explicit = true, .skills = false, .prompts = true },
        .{ .flags = &.{"--no-prompt-templates"}, .explicit = true, .skills = true, .prompts = false },
        .{ .flags = &.{ "-ns", "-np" }, .explicit = true, .skills = false, .prompts = false },
    };
    for (trials) |trial| {
        const extras: []const []const u8 = if (trial.explicit) &literals else &.{};
        const argv = try std.mem.concat(ctx.a, []const u8, &.{ &base, extras, trial.flags });
        const result = try ctx.pi(argv, .{ .input = "/commands\n/reload\n/commands\n/quit\n" });
        const boundary = try std.fmt.allocPrint(ctx.a, "Reloaded: 0 context file(s), {d} skill(s), {d} template(s)", .{
            2 + 2 * @as(usize, @intFromBool(trial.skills)),
            2 + 2 * @as(usize, @intFromBool(trial.prompts)),
        });
        var snapshots = std.mem.splitSequence(u8, result.stdout, boundary);
        const before = snapshots.next() orelse return error.MissingCollisionReload;
        const after = snapshots.next() orelse return error.MissingCollisionReload;
        try t.expect(snapshots.next() == null);
        for ([_][]const u8{ before, after }) |output| {
            for (pairs) |pair| {
                const scope = if (trial.explicit) "temporary" else pair.scope;
                const description = if (trial.explicit) pair.temporary else pair.ambient;
                try Fixture.expectRow(ctx, output, pair.name, .skill, scope, description);
                try Fixture.expectRow(ctx, output, pair.name, .prompt, scope, description);
            }
            for ([_]Fixture.Kind{ .skill, .prompt }) |kind| {
                const enabled = if (kind == .skill) trial.skills else trial.prompts;
                try Fixture.expectRow(ctx, output, "configured-neighbor", kind, if (enabled) "user" else null, "Configured neighbor");
                try Fixture.expectRow(ctx, output, "registered-neighbor", kind, if (enabled) "project" else null, "Registered neighbor");
            }
        }
        try not(result.stdout, "MockExhausted");
        try not(result.stderr, "MockExhausted");
    }
    try eql(collision_settings_json, try ctx.read("agent/settings.json"));
    try eql(registry, try ctx.read(".pi/packages.json"));
    try eql(manifest, try ctx.read("collision-package/package.json"));
    try expect((try ctx.sessionFiles()).len == 0);
}

fn combinedDiscoveryFlagsKeepSiblingWinners(ctx: *Case) !void {
    const Fixture = struct {
        fn expectRows(output: []const u8, wanted: []const []const u8) !void {
            var seen = [_]bool{false} ** 6;
            try expect(wanted.len <= seen.len);
            var lines = std.mem.splitScalar(u8, output, '\n');
            while (lines.next()) |line| {
                const skill = std.mem.indexOf(u8, line, "/skill:short-both-");
                const start = skill orelse (std.mem.indexOf(u8, line, "/short-both-") orelse continue);
                const row = std.mem.trimEnd(u8, line[start..], "\r");
                for (wanted, 0..) |expected, i| {
                    if (!Case.eql(expected, row)) continue;
                    try expect(!seen[i]);
                    seen[i] = true;
                    break;
                } else return error.UnexpectedShortDiscoveryCommand;
            }
            for (seen[0..wanted.len]) |present| try expect(present);
        }
    };

    try ctx.env.put("NO_COLOR", "1");
    try ctx.answers(&.{});
    try ctx.makeDir("child");

    try ctx.write("agent/skills/short-both-ambient/SKILL.md", "---\nname: short-both-ambient\ndescription: eligible profile skill\n---\nFictional profile skill.\n");
    try ctx.write("agent/prompts/short-both-ambient.md", "---\ndescription: eligible profile prompt\n---\nFictional profile prompt.\n");
    try ctx.write("z-first-skills/short-both-shared/SKILL.md", "---\nname: short-both-shared\ndescription: first sibling skill\n---\nFictional first skill.\n");
    try ctx.write("a-second-skills/short-both-shared/SKILL.md", "---\nname: short-both-shared\ndescription: later sibling skill\n---\nFictional later skill.\n");
    try ctx.write("a-second-skills/short-both-second/SKILL.md", "---\nname: short-both-second\ndescription: distinct later skill\n---\nFictional distinct skill.\n");
    try ctx.write("z-first-prompts/short-both-shared.md", "---\ndescription: first sibling prompt\n---\nFictional first prompt.\n");
    try ctx.write("a-second-prompts/short-both-shared.md", "---\ndescription: later sibling prompt\n---\nFictional later prompt.\n");
    try ctx.write("a-second-prompts/short-both-second.md", "---\ndescription: distinct later prompt\n---\nFictional distinct prompt.\n");

    const argv = [_][]const u8{
        "-i",
        "--no-session",
        "--no-approve",
        "--no-tools",
        "--no-context-files",
        "--no-themes",
        "--no-mcp",
        "--no-default-append-system-prompt",
        "--system-prompt",
        "Fictional system",
        "--skill",
        try ctx.path("z-first-skills"),
        "--skill",
        try ctx.path("a-second-skills"),
        "--prompt-template",
        try ctx.path("z-first-prompts"),
        "--prompt-template",
        try ctx.path("a-second-prompts"),
    };
    const explicit_rows = [_][]const u8{
        "/skill:short-both-shared [temporary] first sibling skill",
        "/skill:short-both-second [temporary] distinct later skill",
        "/short-both-shared [temporary] first sibling prompt",
        "/short-both-second [temporary] distinct later prompt",
    };
    const eligible_rows = explicit_rows ++ [_][]const u8{
        "/skill:short-both-ambient [user] eligible profile skill",
        "/short-both-ambient [user] eligible profile prompt",
    };
    const eligible = try ctx.pi(&argv, .{
        .cwd = "child",
        .input = "/commands\n/quit\n",
    });
    try Fixture.expectRows(eligible.stdout, &eligible_rows);

    const disabled = try ctx.pi(&(argv ++ [_][]const u8{ "-ns", "-np" }), .{
        .cwd = "child",
        .input = "/commands\n/reload\n/commands\n/quit\n",
    });
    const boundary = "Reloaded: 0 context file(s), 2 skill(s), 2 template(s)";
    var snapshots = std.mem.splitSequence(u8, disabled.stdout, boundary);
    const before = snapshots.next() orelse return error.MissingShortDiscoveryReload;
    const after = snapshots.next() orelse return error.MissingShortDiscoveryReload;
    try expect(snapshots.next() == null);
    try Fixture.expectRows(before, &explicit_rows);
    try Fixture.expectRows(after, &explicit_rows);
    try not(eligible.stdout, "MockExhausted");
    try not(eligible.stderr, "MockExhausted");
    try not(disabled.stdout, "MockExhausted");
    try not(disabled.stderr, "MockExhausted");
    try expect((try ctx.sessionFiles()).len == 0);
}
