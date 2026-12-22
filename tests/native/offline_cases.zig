//! Offline pipe cases, mapped 1:1 to names in the migration reference.
const std = @import("std");
const Case = @import("case.zig");
const proc = @import("process.zig");

pub const cases = .{
    .{ "test_package_help_is_scoped_and_never_opens_a_registry", packageHelp },
    .{ "test_package_argument_refusals_show_scoped_usage_without_opening_registries", packageUsageRefusals },
    .{ "test_exact_session_id_rejects_unsafe_names_and_conflicting_selection", unsafeIds },
    .{ "test_offline_env_requires_script_even_when_provider_configured", offlineEnv },
    .{ "test_multiline_input_is_one_literal_prompt_not_local_commands", literalMultiline },
    .{ "test_paste_key_guard_and_incomplete_input_are_fail_closed", incompletePaste },
    .{ "test_interactive_themes_are_inert_trust_scoped_and_tty_gated", themes },
    .{ "test_configured_theme_files_respect_project_scope_and_no_themes", configuredThemes },
    .{ "test_no_themes_keeps_explicit_palettes_and_selected_builtin_through_reload", noThemeDiscovery },
    .{ "test_registered_package_palettes_are_opt_in_trust_scoped_and_disabled_before_open", packagePaletteThemes },
    .{ "test_trusted_project_package_member_filters_reload_without_new_scope", projectPackageMemberFilters },
    .{ "test_configured_resource_precedence_is_foreground_and_keeps_explicit_paths", configuredResourcePrecedence },
    .{ "test_invalid_theme_file_never_renders_supplied_escape_sequences", invalidColor },
    .{ "test_model_inspection_json_keeps_unicode_ids_on_one_record", modelUnicode },
    .{ "test_model_explanation_refuses_execution_modes_and_has_bounded_suffixes", explainGuards },
    .{ "test_model_table_is_local_scoped_and_preserves_unknown_capabilities", modelTable },
    .{ "test_model_search_ranks_real_names_and_keeps_the_supplied_scope", ranked },
    .{ "test_model_search_rejects_malformed_metadata_and_ambiguous_mode", catalogRejects },
    .{ "test_settings_show_live_permissions_and_reserved_actions_cannot_be_shadowed", settingsGuards },
    .{ "test_keymaps_allow_only_fixed_nonexecuting_actions", keymap },
    .{ "test_hotkeys_reports_effective_picker_and_profile_shortcuts", effectiveMenuHotkeys },
};

fn packageHelp(ctx: *Case) !void {
    try ctx.env.put("PI_OFFLINE", "1");
    const corrupt = "{broken package registry";
    try ctx.write("agent/packages.json", corrupt);
    try ctx.write(".pi/packages.json", corrupt);
    const examples = [_]struct { cli: []const []const u8, usage: []const u8, detail: []const u8 }{
        .{ .cli = &.{ "install", "--local", "missing-directory", "--help" }, .usage = "pi install <local-directory>", .detail = "Nothing is downloaded or run." },
        .{ .cli = &.{ "list", "-h" }, .usage = "pi list [-l | --local]", .detail = "without loading their resources." },
        .{ .cli = &.{ "remove", "--help" }, .usage = "pi remove <name-or-path>", .detail = "are not deleted." },
        .{ .cli = &.{ "uninstall", "-h" }, .usage = "pi uninstall <name-or-path>", .detail = "never deletes the package directory." },
        .{ .cli = &.{ "update", "--local", "--help" }, .usage = "pi update [name-or-path]", .detail = "does not download" },
    };
    for (examples) |item| {
        const result = try ctx.pi(item.cli, .{ .mock = false });
        try Case.contains(result.stdout, "Usage:");
        try Case.contains(result.stdout, item.usage);
        try Case.contains(result.stdout, item.detail);
        try Case.absent(result.stdout, "missing-directory");
        try std.testing.expectEqualStrings("", result.stderr);
    }
    const quoted = try ctx.pi(&.{ "list", "--", "--help" }, .{ .success = false, .mock = false });
    try Case.absent(quoted.stdout, "Usage:");
    try Case.contains(quoted.stderr, "InvalidPackageArguments");
    try std.testing.expectEqualStrings(corrupt, try ctx.read("agent/packages.json"));
    try std.testing.expectEqualStrings(corrupt, try ctx.read(".pi/packages.json"));
    try std.testing.expect(!(try ctx.exists("missing-directory")));
}

fn packageUsageRefusals(ctx: *Case) !void {
    try ctx.env.put("PI_OFFLINE", "1");
    const corrupt = "{untouched fixture";
    try ctx.write("agent/packages.json", corrupt);
    try ctx.write(".pi/packages.json", corrupt);
    const trials = [_]struct {
        cli: []const []const u8,
        usage: []const u8,
        err: []const u8,
    }{
        .{ .cli = &.{ "install", "--local" }, .usage = "pi install <local-directory>", .err = "MissingPackagePath" },
        .{ .cli = &.{ "list", "fictional-arg" }, .usage = "pi list [-l | --local]", .err = "InvalidPackageArguments" },
        .{ .cli = &.{ "remove", "-l" }, .usage = "pi remove <name-or-path>", .err = "MissingPackageName" },
        .{ .cli = &.{"uninstall"}, .usage = "pi uninstall <name-or-path>", .err = "MissingPackageName" },
        .{ .cli = &.{ "update", "--local", "--fictional-flag" }, .usage = "pi update [name-or-path]", .err = "InvalidPackageArguments" },
        .{ .cli = &.{ "config", "--local", "--resources" }, .usage = "pi config [-l | --local]", .err = "MissingPackageName" },
        .{ .cli = &.{ "config", "fictional-arg", "--resources", "--enable", "skills" }, .usage = "pi config [-l | --local]", .err = "InvalidPackageArguments" },
        .{ .cli = &.{ "config", "fictional-arg", "--resources", "--category", "fictional-flag" }, .usage = "pi config [-l | --local]", .err = "InvalidPackageCategory" },
    };
    for (trials) |trial| {
        const result = try ctx.pi(trial.cli, .{ .success = false, .mock = false });
        try std.testing.expectEqualStrings("", result.stdout);
        try Case.contains(result.stderr, try std.fmt.allocPrint(ctx.a, "Usage: {s}", .{trial.usage}));
        try Case.contains(result.stderr, try std.fmt.allocPrint(ctx.a, "pi: {s}", .{trial.err}));
        try Case.absent(result.stderr, "fictional-arg");
        try Case.absent(result.stderr, "fictional-flag");
    }

    // Valid command syntax with malformed registry data is not a usage error.
    const local = try ctx.pi(&.{ "list", "--local" }, .{ .success = false, .mock = false });
    try Case.absent(local.stderr, "Usage:");
    try Case.contains(local.stderr, "pi: ");
    try std.testing.expectEqualStrings(corrupt, try ctx.read("agent/packages.json"));
    try std.testing.expectEqualStrings(corrupt, try ctx.read(".pi/packages.json"));
}

fn append(ctx: *Case, a: []const []const u8, b: []const []const u8) ![]const []const u8 {
    return std.mem.concat(ctx.a, []const u8, &.{ a, b });
}

fn unsafeIds(ctx: *Case) !void {
    const too_long = [_]u8{'a'} ** 129;
    for ([_][]const u8{ "../out", ".thing", "foo:", "A B", &too_long }) |id| {
        const out = try ctx.pi(&.{ "--session-id", id, "-p", "x" }, .{ .success = false });
        try Case.contains(out.stderr, "InvalidSessionId");
    }
    for ([_][]const []const u8{
        &.{"--continue"}, &.{ "--session", "s" }, &.{"--resume"}, &.{ "--session-id", "s" },
    }) |flags| _ = try ctx.pi(try append(ctx, try append(ctx, &.{ "--session-id", "a" }, flags), &.{ "-p", "x" }), .{ .success = false });

    var walker = try ctx.dir.walk(ctx.a);
    defer walker.deinit();
    while (try walker.next(ctx.io)) |entry|
        try std.testing.expect(!std.mem.endsWith(u8, entry.basename, ".jsonl"));
}

fn offlineEnv(ctx: *Case) !void {
    for ([_][]const u8{ "1", "YES", " true " }) |value| {
        try ctx.env.put("PI_OFFLINE", value);
        const invalid = try ctx.pi(&.{ "--provider", "openai", "--no-session", "-p", "no script" }, .{ .mock = false, .success = false });
        try Case.contains(invalid.stderr, "ExpectedMockScript");
        const valid = try ctx.pi(&.{ "--mock-script", try ctx.path("answers.json"), "--no-session", "-p", "scripted" }, .{ .mock = false });
        try Case.contains(valid.stdout, "hello");
    }
}

fn literalMultiline(ctx: *Case) !void {
    try ctx.answers(&.{ "ok", "ok again" });
    const out = try ctx.pi(&.{ "-i", "--no-tools" }, .{
        .input = "/paste\n  code block\n/quit\n\n/new\n/send\n" ++ "/paste\nignored\n/cancel\n" ++
            "\x1b[200~/name accidental\n/export leaked.html\x1b[201~\n/quit\n",
    });
    try Case.contains(out.stdout, "ok again");
    const sessions = try ctx.sessionFiles();
    try std.testing.expectEqual(@as(usize, 1), sessions.len);
    try ctx.expectUsers(sessions[0], &.{ "  code block\n/quit\n\n/new", "/name accidental\n/export leaked.html" });
    try std.testing.expect(!(try ctx.exists("leaked.html")));
    try Case.absent(out.stdout, "\x1b");
}

fn incompletePaste(ctx: *Case) !void {
    const out = try ctx.pi(&.{ "-i", "--no-tools" }, .{ .input = "\x1b[200~/login openai dummy-fixture\x1b[201~\n/quit\n" });
    try Case.contains(out.stdout, "Paste discarded");
    try Case.absent(out.stdout, "dummy-fixture");
    try Case.absent(out.stderr, "dummy-fixture");
    try std.testing.expect(!(try ctx.exists("agent/credentials")));
    for ([_][]const u8{ "/paste\nunfinished", "\x1b[200~incomplete\n/quit\n" }) |raw| {
        const failed = try ctx.pi(&.{ "-i", "--no-tools" }, .{ .input = raw, .success = false });
        try Case.contains(failed.stderr, "UnterminatedPaste");
    }
    try std.testing.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn themes(ctx: *Case) !void {
    const template = ",\"vars\":{\"x\":\"#123\"},\"colors\":{\"accent\":\"x\",\"success\":240,\"error\":\"okhsl(20 72% 67%)\"}}";
    try ctx.write("agent/themes/global.json", "{\"name\":\"global-theme\"" ++ template);
    try ctx.write(".pi/themes/local.json", "{\"name\":\"local-theme\"" ++ template);
    try ctx.write("agent/settings.json", "{\"theme\":\"global-theme\",\"tuiMode\":\"fullscreen\"}");
    try ctx.write("extra/explicit.json", "{\"name\":\"explicit-theme\"" ++ template);

    const untrusted = try ctx.pi(&.{ "-i", "--no-session", "--theme", "extra" }, .{
        .input = "/theme\n/theme explicit-theme\n/theme\n/quit\n",
    });
    try Case.contains(untrusted.stdout, "* global-theme");
    try Case.contains(untrusted.stdout, "* explicit-theme");
    try Case.absent(untrusted.stdout, "local-theme");
    try Case.absent(untrusted.stdout, "\x1b");
    const approved = try ctx.pi(&.{ "-i", "--no-session", "--approve", "--use-theme", "local-theme", "--tui-mode", "fullscreen" }, .{
        .input = "/theme\n/quit\n",
    });
    try Case.contains(approved.stdout, "* local-theme");
    try Case.absent(approved.stdout, "\x1b");
    const off = try ctx.pi(&.{ "-i", "--no-session", "--no-themes", "--theme", "missing", "--use-theme", "light" }, .{
        .input = "/theme\n/quit\n",
    });
    try Case.contains(off.stdout, "* light");
    try Case.absent(off.stdout, "global-theme");
    _ = try ctx.pi(&.{ "-i", "--no-session", "--use-theme", "not-a-theme" }, .{ .success = false });
    _ = try ctx.pi(&.{ "-i", "--no-session", "--tui-mode", "broken" }, .{ .success = false });
}

fn configuredThemes(ctx: *Case) !void {
    try ctx.env.put("PI_OFFLINE", "1");
    const colors = ",\"colors\":{\"accent\":29,\"success\":42,\"error\":160}}";
    try ctx.write("agent/settings.json", "{\"themes\":[\"chosen/reader.json\"],\"theme\":\"reader-palette\"}");
    try ctx.write("agent/chosen/reader.json", "{\"name\":\"reader-palette\"" ++ colors);
    try ctx.write("agent/chosen/unused.json", "{\"name\":\"unlisted-palette\"" ++ colors);
    try ctx.write(".pi/settings.json", "{\"themes\":[\"palettes/project.json\"],\"theme\":\"project-palette\"}");
    try ctx.write(".pi/palettes/project.json", "{\"name\":\"project-palette\"" ++ colors);

    const untrusted = try ctx.pi(&.{ "-i", "--no-session", "--no-approve" }, .{ .input = "/theme\n/quit\n" });
    try Case.contains(untrusted.stdout, "* reader-palette");
    try Case.absent(untrusted.stdout, "project-palette");
    try Case.absent(untrusted.stdout, "unlisted-palette");
    try Case.absent(untrusted.stdout, "\x1b");

    const approved = try ctx.pi(&.{ "-i", "--no-session", "--approve" }, .{ .input = "/theme\n/reload\n/theme\n/quit\n" });
    try Case.contains(approved.stdout, "* project-palette");
    try Case.contains(approved.stdout, "reader-palette");
    try Case.contains(approved.stdout, "Reloaded");
    try Case.absent(approved.stdout, "unlisted-palette");
    try Case.absent(approved.stdout, "\x1b");

    try ctx.write(".pi/settings.json", "{\"themes\":[\"palettes\"],\"theme\":\"directory-palette\"}");
    try ctx.write(".pi/palettes/entry.json", "{\"name\":\"directory-palette\"" ++ colors);
    try ctx.write(".pi/palettes/sub/nested.json", "{\"name\":\"nested-palette\"" ++ colors);
    const directories = try ctx.pi(&.{ "-i", "--no-session", "--approve" }, .{ .input = "/theme\n/reload\n/theme\n/quit\n" });
    try Case.contains(directories.stdout, "* directory-palette");
    try Case.contains(directories.stdout, "project-palette");
    try Case.contains(directories.stdout, "Reloaded");
    try Case.absent(directories.stdout, "nested-palette");
    try Case.absent(directories.stdout, "\x1b");

    try ctx.write("outside.json", "{\"name\":\"not-approved-palette\"" ++ colors);
    try ctx.write(".pi/settings.json", "{\"themes\":[\"../outside.json\"]}");
    const denied = try ctx.pi(&.{ "-i", "--no-session", "--approve" }, .{ .input = "/theme\n/quit\n", .success = false });
    try Case.contains(denied.stderr, "InvalidConfiguredThemePath");
    try Case.absent(denied.stdout, "not-approved-palette");
    try Case.absent(denied.stderr, "not-approved-palette");
    const disabled = try ctx.pi(&.{ "-i", "--no-session", "--approve", "--no-themes", "--use-theme", "light" }, .{ .input = "/theme\n/quit\n" });
    try Case.contains(disabled.stdout, "* light");
    try Case.absent(disabled.stdout, "reader-palette");
    const one_shot = try ctx.pi(&.{ "--no-session", "--approve", "-p", "synthetic" }, .{});
    try Case.contains(one_shot.stdout, "hello");
    try Case.absent(one_shot.stdout, "not-approved-palette");
}

fn noThemeDiscovery(ctx: *Case) !void {
    try ctx.write("agent/themes/profile-ambient.json", "{\"name\":\"profile-ambient\",\"colors\":{\"accent\":29}}");
    try ctx.write(".pi/themes/project-ambient.json", "{\"name\":\"project-ambient\",\"colors\":{\"accent\":30}}");
    try ctx.write("agent/selected/palette.json", "{\"name\":\"profile-configured\",\"colors\":{\"accent\":31}}");
    try ctx.write("agent/settings.json", "{\"themes\":[\"selected/palette.json\"],\"theme\":\"light\"}");
    try ctx.write("theme-file.json", "{\"name\":\"file-choice\",\"colors\":{\"accent\":42}}");
    try ctx.write("theme-directory/demo.json", "{\"name\":\"directory-choice\",\"colors\":{\"accent\":87}}");
    try ctx.write("theme-directory/nested/hidden.json", "{\"name\":\"nested-hidden\",\"colors\":{\"accent\":88}}");

    const common = [_][]const u8{ "-i", "--no-session", "--no-tools", "--no-context-files", "--no-skills", "--no-prompt-templates", "--approve" };
    const list = "/theme\n/quit\n";
    const reload = "/theme\n/reload\n/theme\n/quit\n";
    const normal = try ctx.pi(&common, .{ .input = list });
    for ([_][]const u8{ "profile-ambient", "project-ambient", "profile-configured" }) |name|
        try Case.contains(normal.stdout, name);

    // This file stays the same throughout the following offline app runs.
    const project_settings = "{\"theme\":\"light\",\"themes\":[\"../not-a-palette.json\"]}";
    try ctx.write(".pi/settings.json", project_settings);
    const off = common ++ [_][]const u8{"--no-themes"};
    const choices = [_][]const u8{ "--theme", "theme-file.json", "--theme", "theme-directory" };
    const explicit = try ctx.pi(&(off ++ choices ++ [_][]const u8{ "--use-theme", "directory-choice" }), .{ .input = reload });
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, explicit.stdout, "* directory-choice"));
    try Case.contains(explicit.stdout, "  file-choice");
    try Case.contains(explicit.stdout, "Reloaded:");
    for ([_][]const u8{ "profile-ambient", "project-ambient", "profile-configured", "nested-hidden", "* light", "\x1b" }) |text|
        try Case.absent(explicit.stdout, text);

    const builtin = try ctx.pi(&(off ++ choices), .{ .input = reload });
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, builtin.stdout, "* light"));
    try Case.contains(builtin.stdout, "  directory-choice");
    try Case.contains(builtin.stdout, "Reloaded:");
    try Case.absent(builtin.stdout, "profile-configured");

    const hidden = try ctx.pi(&(off ++ choices ++ [_][]const u8{ "--use-theme", "project-ambient" }), .{ .input = list, .success = false });
    try Case.contains(hidden.stderr, "UnknownTheme");
    try Case.absent(hidden.stdout, "* light");

    try ctx.write("invalid-present.json", "{\"name\":\"bad-color\",\"colors\":{\"accent\":\"\\u001b[2J\"}}");
    const denied = try ctx.pi(&(off ++ [_][]const u8{ "--theme", "invalid-present.json", "--use-theme", "light" }), .{ .input = list, .success = false });
    try Case.contains(denied.stderr, "InvalidColor");
    try Case.absent(denied.stdout, "\x1b");
    try Case.absent(denied.stderr, "\x1b");
    try std.testing.expectEqualStrings(project_settings, try ctx.read(".pi/settings.json"));
    try std.testing.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn packagePaletteThemes(ctx: *Case) !void {
    try ctx.env.put("PI_OFFLINE", "1");
    const rows = [_]struct { root: []const u8, manifest: []const u8, palette: []const u8 }{
        .{ .root = "personal-pkg", .manifest = "{\"name\":\"personal-fixture\",\"pi\":{\"prompts\":[\"prompt.md\"],\"themes\":[\"palettes/theme.json\"]}}", .palette = "{\"name\":\"personal-package-palette\",\"colors\":{\"accent\":21}}" },
        .{ .root = "project-pkg", .manifest = "{\"name\":\"project-fixture\",\"pi\":{\"prompts\":[\"prompt.md\"],\"themes\":[\"./palettes/theme.json\"]}}", .palette = "{\"name\":\"project-package-palette\",\"colors\":{\"accent\":42}}" },
    };
    for (rows) |row| {
        try ctx.write(try std.fmt.allocPrint(ctx.a, "{s}/package.json", .{row.root}), row.manifest);
        try ctx.write(try std.fmt.allocPrint(ctx.a, "{s}/prompt.md", .{row.root}), "owned offline prompt fixture");
        try ctx.write(try std.fmt.allocPrint(ctx.a, "{s}/palettes/theme.json", .{row.root}), row.palette);
        try ctx.write(try std.fmt.allocPrint(ctx.a, "{s}/palettes/undeclared.json", .{row.root}), "must not open this undeclared sibling");
    }
    _ = try ctx.pi(&.{ "install", "./personal-pkg" }, .{ .mock = false });
    _ = try ctx.pi(&.{ "install", "--local", "./project-pkg" }, .{ .mock = false });
    const base = [_][]const u8{ "-i", "--no-session", "--no-tools", "--no-skills", "--no-prompt-templates", "--no-context-files" };
    const inspect = "/theme\n/reload\n/theme\n/quit\n";
    const normal = try ctx.pi(&(base ++ [_][]const u8{"--approve"}), .{ .input = inspect });
    try Case.absent(normal.stdout, "personal-package-palette");
    try Case.absent(normal.stdout, "project-package-palette");
    const personal = try ctx.pi(&(base ++ [_][]const u8{ "--no-approve", "--package-themes", "--use-theme", "personal-package-palette" }), .{ .input = inspect });
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, personal.stdout, "* personal-package-palette"));
    try Case.absent(personal.stdout, "project-package-palette");
    const trusted = try ctx.pi(&(base ++ [_][]const u8{ "--approve", "--package-themes", "--use-theme", "project-package-palette" }), .{ .input = inspect });
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, trusted.stdout, "* project-package-palette"));
    try Case.contains(trusted.stdout, "  personal-package-palette");
    try Case.contains(trusted.stdout, "Reloaded:");
    try Case.absent(trusted.stdout, "\x1b");

    try ctx.write("project-pkg/palettes/theme.json", "invalid owned palette");
    try ctx.write("personal-pkg/package.json", "invalid owned manifest");
    try ctx.write("direct-palette.json", "{\"name\":\"explicit-fixture-palette\",\"colors\":{\"accent\":64}}");
    const disabled = try ctx.pi(&(base ++ [_][]const u8{ "--approve", "--package-themes", "--no-themes", "--theme", "not-created.json", "--theme", "direct-palette.json", "--use-theme", "explicit-fixture-palette" }), .{ .input = inspect });
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, disabled.stdout, "* explicit-fixture-palette"));
    try Case.contains(disabled.stdout, "Reloaded:");
    try Case.absent(disabled.stdout, "personal-package-palette");
    try Case.absent(disabled.stdout, "project-package-palette");
    try std.testing.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn projectPackageMemberFilters(ctx: *Case) !void {
    try ctx.env.put("PI_OFFLINE", "1");
    try ctx.env.put("NO_COLOR", "1");
    const policy_leaf = ".pi/settings.json";
    const flag = "--project-package-member-filters";
    const first = "Owned first winner description";
    const later = "Owned replacement description";
    const catalog = "/commands\n/quit\n";
    const common = [_][]const u8{ "-i", "--no-session", "--no-context-files", "--no-themes", "--no-mcp" };
    try Case.relative(policy_leaf);

    const files = [_]struct { path: []const u8, data: []const u8 }{
        .{ .path = "owned-shared/package.json", .data = "{\"name\":\"shared-source\",\"pi\":{\"prompts\":[\"first/review.md\",\"later/review.md\",\"ordinary/default-only.md\"]}}" },
        .{ .path = "owned-shared/first/review.md", .data = "---\ndescription: " ++ first ++ "\n---\nFirst owned body $1." },
        .{ .path = "owned-shared/later/review.md", .data = "---\ndescription: " ++ later ++ "\n---\nReplacement owned body $1." },
        .{ .path = "owned-shared/ordinary/default-only.md", .data = "Admitted by the registry without this explicit policy." },
        .{ .path = "owner-project-twin/package.json", .data = "{\"name\":\"same-display\",\"pi\":{\"prompts\":[\"project-twin.md\"]}}" },
        .{ .path = "owner-project-twin/project-twin.md", .data = "Owned project twin." },
        .{ .path = "owner-personal-twin/package.json", .data = "{\"name\":\"same-display\",\"pi\":{\"prompts\":[\"personal-twin.md\"]}}" },
        .{ .path = "unregistered-control/package.json", .data = "Invalid fixture outside the registries; must stay unread." },
        .{ .path = "owner-personal-twin/personal-twin.md", .data = "Owned personal twin." },
    };
    for (files) |file| try ctx.write(file.path, file.data);

    const Row = struct { name: []const u8, path: []const u8 };
    const shared: Row = .{ .name = "shared-source", .path = try ctx.dir.realPathFileAlloc(ctx.io, "owned-shared", ctx.a) };
    const local_twin: Row = .{ .name = "same-display", .path = try ctx.dir.realPathFileAlloc(ctx.io, "owner-project-twin", ctx.a) };
    const personal_twin: Row = .{ .name = "same-display", .path = try ctx.dir.realPathFileAlloc(ctx.io, "owner-personal-twin", ctx.a) };
    try std.testing.expect(!Case.eql(local_twin.path, personal_twin.path));
    const project_registry = try std.json.Stringify.valueAlloc(ctx.a, [_]Row{ shared, local_twin }, .{});
    const owner_registry = try std.json.Stringify.valueAlloc(ctx.a, [_]Row{ shared, personal_twin }, .{});
    try ctx.write(".pi/packages.json", project_registry);
    try ctx.write("agent/packages.json", owner_registry);
    const scope = try std.fmt.allocPrint(ctx.a, "path:{s}", .{shared.path});
    const personal = try std.fmt.allocPrint(ctx.a, "path:{s}", .{personal_twin.path});
    const trap = try std.fmt.allocPrint(ctx.a, "path:{s}", .{try ctx.dir.realPathFileAlloc(ctx.io, "unregistered-control", ctx.a)});
    const Field = struct { source: []const u8, prompts: []const []const u8 };
    const initial_policy = try std.json.Stringify.valueAlloc(ctx.a, .{ .packages = [_]Field{
        .{ .source = scope, .prompts = &.{"first/review.md"} },
        .{ .source = personal, .prompts = &.{} },
        .{ .source = trap, .prompts = &.{"never-admitted.md"} },
    } }, .{});
    const changed_policy = try std.json.Stringify.valueAlloc(ctx.a, .{ .packages = [_]Field{
        .{ .source = scope, .prompts = &.{"later/review.md"} },
        .{ .source = personal, .prompts = &.{} },
        .{ .source = trap, .prompts = &.{"never-admitted.md"} },
    } }, .{});
    const BadField = struct { source: []const u8, prompts: bool = false };
    const invalid_policy = try std.json.Stringify.valueAlloc(ctx.a, .{ .packages = [_]BadField{.{ .source = scope }} }, .{});
    try ctx.write(policy_leaf, initial_policy);

    try ctx.answers(&.{});
    const default = try ctx.pi(&(common ++ [_][]const u8{ "--no-tools", "--approve" }), .{ .input = catalog });
    try Case.contains(default.stdout, "/review [project] " ++ first);
    try Case.contains(default.stdout, "/default-only [project]");
    try Case.contains(default.stdout, "/project-twin [project]");
    try Case.contains(default.stdout, "/personal-twin [user]");
    try Case.absent(default.stdout, later);
    try Case.absent(default.stdout, "/review [user]");
    for ([_][]const []const u8{ &.{flag}, &.{ flag, "--no-approve" } }) |untrusted| {
        const argv = try std.mem.concat(ctx.a, []const u8, &.{ &common, &.{"--no-tools"}, untrusted });
        const off = try ctx.pi(argv, .{ .input = catalog });
        try Case.contains(off.stdout, "/review [user] " ++ first);
        try Case.contains(off.stdout, "/default-only [user]");
        try Case.contains(off.stdout, "/personal-twin [user]");
        try Case.absent(off.stdout, "/project-twin");
        try Case.absent(off.stdout, "/review [project]");
    }
    for ([_][]const []const u8{ &.{ "--mode", "rpc" }, &.{ "--mode", "json" }, &.{ "-p", "No request should run." } }) |not_foreground| {
        const argv = try std.mem.concat(ctx.a, []const u8, &.{ &.{flag}, not_foreground });
        const denied = try ctx.pi(argv, .{ .success = false });
        try Case.contains(denied.stderr, "ProjectPackageMemberFiltersRequireInteractive");
        try std.testing.expectEqualStrings("", denied.stdout);
    }

    // Existing offline mock/tool fixture only: update the same owned settings
    // leaf twice. Neither registration nor a manifest is a writable target.
    const Write = struct {
        id: []const u8,
        name: []const u8 = "write",
        arguments: struct { path: []const u8 = policy_leaf, content: []const u8 },
    };
    const Step = struct {
        content: ?[]const u8 = null,
        tool_calls: []const Write = &.{},
        expect: struct {
            tools: []const []const u8 = &.{"write"},
            last_contains: ?[]const u8 = null,
            last_tool_call_id: ?[]const u8 = null,
            last_is_error: ?bool = null,
        } = .{},
    };
    try ctx.answersValue([_]Step{
        .{ .content = "Offline first body confirmed", .expect = .{ .last_contains = "First owned body before." } },
        .{ .tool_calls = &.{.{ .id = "write-valid-policy-fixture", .arguments = .{ .content = changed_policy } }}, .expect = .{ .last_contains = "Refresh only the owned test policy." } },
        .{ .content = "Offline valid edit confirmed", .expect = .{ .last_tool_call_id = "write-valid-policy-fixture", .last_is_error = false } },
        .{ .content = "Offline replacement body confirmed", .expect = .{ .last_contains = "Replacement owned body after." } },
        .{ .tool_calls = &.{.{ .id = "write-invalid-policy-fixture", .arguments = .{ .content = invalid_policy } }}, .expect = .{ .last_contains = "Refuse the malformed owned test policy." } },
        .{ .content = "Offline invalid edit confirmed", .expect = .{ .last_tool_call_id = "write-invalid-policy-fixture", .last_is_error = false } },
        .{ .content = "Offline retained body confirmed", .expect = .{ .last_contains = "Replacement owned body retained." } },
    });
    const run = try ctx.pi(&(common ++ [_][]const u8{ "--approve", flag, "--tools", "write" }), .{
        .input = "/commands\n/review before\nRefresh only the owned test policy.\n/reload\n/commands\n/review after\n" ++
            "Refuse the malformed owned test policy.\n/reload\n/commands\n/review retained\n/quit\n",
    });
    const stdout = run.stdout;
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, stdout, "/review [project] " ++ first));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, stdout, "/review [project] " ++ later));
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, stdout, "/project-twin [project]"));
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, stdout, "/personal-twin [user]"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, stdout, "Reloaded: 0 context file(s), 0 skill(s), 3 template(s)"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, stdout, "InvalidPackagePromptFilter"));
    for ([_][]const u8{ "Offline first body confirmed", "Offline valid edit confirmed", "Offline replacement body confirmed", "Offline invalid edit confirmed", "Offline retained body confirmed" }) |message|
        try Case.contains(stdout, message);
    for ([_][]const u8{ "/default-only", "/review [user]", "never-admitted", "MockExhausted", "MockMessageMismatch", "MockToolSetMismatch" }) |message|
        try Case.absent(stdout, message);
    try std.testing.expectEqualStrings(invalid_policy, try ctx.read(policy_leaf));
    try std.testing.expectEqualStrings(project_registry, try ctx.read(".pi/packages.json"));
    try std.testing.expectEqualStrings(owner_registry, try ctx.read("agent/packages.json"));
    for (files) |file| try std.testing.expectEqualStrings(file.data, try ctx.read(file.path));
    try std.testing.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn configuredResourcePrecedence(ctx: *Case) !void {
    try ctx.env.put("PI_OFFLINE", "1");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.answers(&.{});
    const flag = "--prefer-configured-resources";
    const config = "{\"skills\":[\"config/skill-rank.md\"],\"prompts\":[\"config/rank.md\"]}";
    try ctx.write(".pi/settings.json", config);
    try ctx.write("agent/settings.json", config);
    const scopes = [_]struct { skill: []const u8, prompt: []const u8, label: []const u8 }{
        .{ .skill = ".pi/skills/rank.md", .prompt = ".pi/prompts/rank.md", .label = "Project conventional" },
        .{ .skill = ".pi/config/skill-rank.md", .prompt = ".pi/config/rank.md", .label = "Project configured" },
        .{ .skill = "agent/skills/rank.md", .prompt = "agent/prompts/rank.md", .label = "Profile conventional" },
        .{ .skill = "agent/config/skill-rank.md", .prompt = "agent/config/rank.md", .label = "Profile configured" },
        .{ .skill = "explicit/skill-rank.md", .prompt = "explicit/rank.md", .label = "Explicit resource" },
    };
    for (scopes) |item| {
        try ctx.write(item.skill, try std.fmt.allocPrint(ctx.a, "---\nname: rank\ndescription: {s} skill\n---\nFictional skill.", .{item.label}));
        try ctx.write(item.prompt, try std.fmt.allocPrint(ctx.a, "---\ndescription: {s} prompt\n---\nFictional template.", .{item.label}));
    }
    const common = [_][]const u8{
        "-i",                                "--no-session",    "--no-tools",       "--no-context-files", "--no-themes", "--no-mcp",
        "--no-default-append-system-prompt", "--system-prompt", "Fictional system",
    };
    const variants = [_]struct { options: []const []const u8, scope: []const u8, label: []const u8 }{
        .{ .options = &.{"--approve"}, .scope = "project", .label = "Project conventional" },
        .{ .options = &.{ flag, "--approve" }, .scope = "project", .label = "Project configured" },
        .{ .options = &.{ flag, "--no-approve" }, .scope = "user", .label = "Profile configured" },
        .{
            .options = &.{ flag, "--approve", "--skill", "./explicit/skill-rank.md", "--prompt-template", "./explicit/rank.md" },
            .scope = "temporary",
            .label = "Explicit resource",
        },
    };
    for (variants) |variant| {
        const argv = try append(ctx, &common, variant.options);
        const result = try ctx.pi(argv, .{ .input = "/commands\n/reload\n/commands\n/quit\n" });
        const skill = try std.fmt.allocPrint(ctx.a, "/skill:rank [{s}] {s} skill", .{ variant.scope, variant.label });
        const prompt = try std.fmt.allocPrint(ctx.a, "/rank [{s}] {s} prompt", .{ variant.scope, variant.label });
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, result.stdout, skill));
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, result.stdout, prompt));
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, result.stdout, "/skill:rank ["));
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, result.stdout, "/rank ["));
        try Case.contains(result.stdout, "Reloaded: 0 context file(s), 1 skill(s), 1 template(s)");
        try Case.absent(result.stdout, "MockExhausted");
    }
    const denied = try ctx.pi(&.{ flag, "--mode", "rpc" }, .{ .success = false });
    try Case.contains(denied.stderr, "ConfiguredResourcePrecedenceRequiresInteractive");
    try std.testing.expectEqualStrings("", denied.stdout);
    try std.testing.expectEqualStrings(config, try ctx.read(".pi/settings.json"));
    try std.testing.expectEqualStrings(config, try ctx.read("agent/settings.json"));
    try std.testing.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn invalidColor(ctx: *Case) !void {
    try ctx.write("bad.json", "{\"name\":\"x\",\"colors\":{\"accent\":\"\\u001b[2J\"}}");
    const out = try ctx.pi(&.{ "-i", "--no-session", "--theme", "bad.json" }, .{ .success = false });
    try Case.contains(out.stderr, "InvalidColor");
    try Case.absent(out.stdout, "\x1b");
    try Case.absent(out.stderr, "\x1b");
    const ignored = try ctx.pi(&.{ "--theme", "bad.json", "--no-session", "-p", "test" }, .{});
    try Case.contains(ignored.stdout, "hello");
}

fn modelUnicode(ctx: *Case) !void {
    const id = "café-🌔-\u{2028}-\u{2068}-\u{009b}";
    try ctx.write("unicode-models.json", "{\"providers\":{\"local-catalog\":{\"api\":\"openai-completions\",\"baseUrl\":\"https://example.invalid/v1\"," ++
        "\"models\":[{\"id\":\"café-🌔-\\u2028-\\u2068-\\u009b\"}]}}}");
    const common_args: []const []const u8 = &.{ "--offline", "--models-file", "unicode-models.json", "--provider", "local-catalog", "--mode", "json" };
    for ([_][]const []const u8{
        &.{ "--explain-model", "CAFÉ" },
        &.{ "--list-models", "café", "--model-search", "selector" },
    }, 0..) |extra, i| {
        const run = try ctx.pi(try append(ctx, common_args, extra), .{ .mock = false });
        for (run.stdout) |byte| try std.testing.expect(byte <= 127);
        const lines = try ctx.jsonLines(run.stdout);
        try std.testing.expectEqual(@as(usize, 1), lines.len);
        var row = lines[0];
        if (i == 0) {
            try std.testing.expectEqualStrings("resolved", try Case.jsonText(try Case.field(row, "status")));
            row = try Case.field(row, "model");
        }
        try std.testing.expectEqualStrings(id, try Case.jsonText(try Case.field(row, "id")));
        try std.testing.expectEqualStrings("local-catalog", try Case.jsonText(try Case.field(row, "provider")));
    }
}

fn explainGuards(ctx: *Case) !void {
    for ([_][]const []const u8{
        &.{"--list-models"},          &.{ "--model-search", "scope" },            &.{ "--mode", "rpc" },
        &.{ "--model", "different" }, &.{ "--provider", "mock", "-p", "prompt" }, &.{ "--models", "gpt*" },
        &.{ "--thinking", "high" },   &.{ "--session", "state.jsonl" },           &.{ "--explain-model", "second" },
        &.{"@file.txt"},
    }) |flags| {
        const out = try ctx.pi(try append(ctx, &.{ "--explain-model", "gpt-4o" }, flags), .{ .mock = false, .success = false });
        try std.testing.expectEqualStrings("", out.stdout);
    }
    const long = [_]u8{'x'} ** 385;
    for ([_][]const u8{ &long, "missing" ++ (":high" ** 17) }) |query| {
        const out = try ctx.pi(&.{ "--explain-model", query }, .{ .mock = false, .success = false });
        try std.testing.expectEqualStrings("", out.stdout);
    }
    const out = try ctx.pi(&.{ "--explain-model", ":high", "--mode", "json" }, .{ .mock = false });
    const row = try ctx.parse(out.stdout);
    try std.testing.expectEqual(@as(usize, 1), row.object.count());
    try std.testing.expectEqualStrings("not-found", try Case.jsonText(try Case.field(row, "status")));
    try std.testing.expect(!(try ctx.exists("state.jsonl")));
}

const table_base = [_][]const u8{ "--offline", "--models-file", "catalog.json", "--provider", "lab", "--list-models" };

fn table(ctx: *Case, extra: []const []const u8, expected: []const []const []const u8) !void {
    const args = try append(ctx, try append(ctx, &table_base, extra), &.{ "--model-search", "list" });
    const out = try ctx.pi(args, .{ .mock = false });
    try Case.absent(out.stdout, "private-route");
    try Case.absent(out.stderr, "private-route");
    var lines = std.mem.tokenizeAny(u8, out.stdout, "\r\n");
    for (expected) |row| {
        const line = lines.next() orelse return error.MissingTableRow;
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        for (row) |field| try std.testing.expectEqualStrings(field, fields.next() orelse return error.MissingTableField);
        try std.testing.expect(fields.next() == null);
    }
    try std.testing.expect(lines.next() == null);
}

fn modelTable(ctx: *Case) !void {
    try ctx.write("catalog.json", "{\"providers\":{\"lab\":{\"baseUrl\":\"http://127.0.0.1:9/private-route\",\"api\":\"openai-completions\",\"models\":[" ++
        "{\"id\":\"a\",\"name\":\"Secret alias\",\"rank\":8,\"label\":\"cache\"}," ++
        "{\"id\":\"z\",\"name\":\"Local\",\"rank\":2,\"contextWindow\":1050000,\"maxTokens\":1150,\"reasoning\":false,\"input\":[\"text\"]}," ++
        "{\"id\":\"gpt-5.2-codex\",\"name\":\"Code\",\"contextWindow\":200000,\"maxTokens\":1250,\"reasoning\":true,\"input\":[\"text\",\"image\"]}" ++
        "]}}}");
    const header: []const []const u8 = &.{ "provider", "model", "context", "max-out", "thinking", "images" };
    const gpt: []const []const u8 = &.{ "lab", "gpt-5.2-codex", "200K", "1.3K", "yes", "yes" };
    const z: []const []const u8 = &.{ "lab", "z", "1.1M", "1.1K", "no", "no" };
    const a: []const []const u8 = &.{ "lab", "a", "?", "?", "?", "?" };
    try table(ctx, &.{}, &.{ header, gpt, z, a });
    try table(ctx, &.{"codex52/LAB"}, &.{ header, gpt });
    try table(ctx, &.{"cache"}, &.{ header, a });
    try table(ctx, &.{"alias"}, &.{&.{ "No", "matching", "models." }});
    try table(ctx, &.{ "--models", "a,z" }, &.{ header, z, a });
    const literal = try ctx.pi(try append(ctx, &table_base, &.{"alias"}), .{ .mock = false });
    try std.testing.expectEqualStrings("lab/a\tSecret alias", std.mem.trim(u8, literal.stdout, " \r\n\t"));
    try std.testing.expectEqualStrings("", (try ctx.pi(try append(ctx, &table_base, &.{"codex52"}), .{ .mock = false })).stdout);
    const listing = try ctx.pi(try append(ctx, &table_base, &.{ "cache", "--model-search", "list", "--mode", "json" }), .{ .mock = false });
    const record = try ctx.parse(listing.stdout);
    try std.testing.expectEqualStrings("a", try Case.jsonText(try Case.field(record, "id")));
    try std.testing.expectEqual(@as(i64, 8), (try Case.field(record, "rank")).integer);
    try std.testing.expectEqualStrings("cache", try Case.jsonText(try Case.field(record, "label")));
    try Case.absent(listing.stdout, "private-route");
    const absent_run = try ctx.pi(try append(ctx, &table_base, &.{ "absent", "--model-search", "list", "--mode", "json" }), .{ .mock = false });
    try std.testing.expectEqualStrings("", absent_run.stdout);
    try std.testing.expect(!(try ctx.exists("sessions")));
    try std.testing.expect(!(try ctx.exists("agent")));
}

fn ids(ctx: *Case, style: []const u8, query: []const u8, flags: []const []const u8) ![]const []const u8 {
    const args = try append(ctx, try append(ctx, &table_base, &.{ query, "--model-search", style, "--mode", "json" }), flags);
    const results = try ctx.jsonLines((try ctx.pi(args, .{ .mock = false })).stdout);
    const found = try ctx.a.alloc([]const u8, results.len);
    for (results, found) |row, *name| name.* = try Case.jsonText(try Case.field(row, "id"));
    return found;
}

fn ranked(ctx: *Case) !void {
    try ctx.write("catalog.json", "{\"providers\":{\"lab\":{\"baseUrl\":\"http://127.0.0.1:9/v1\",\"api\":\"openai-completions\",\"models\":[" ++
        "{\"id\":\"qwen3.8-27b-draft\",\"name\":\"Draft\",\"rank\":8}," ++
        "{\"id\":\"qwen3.8-27b\",\"name\":\"Qwen3.8 27B\"},{\"id\":\"llama-3b\",\"name\":\"Llama 3B\",\"rank\":1}," ++
        "{\"id\":\"analysis\",\"name\":\"ΣΧΕΔΙΟ\",\"label\":\"rapid\"},{\"id\":\"mistral-small-2603\",\"name\":\"Mistral Small 4\"}" ++
        "]}}}");
    for ([_][]const u8{ "selector", "scope" }) |style| {
        try Case.expectStringList(&.{ "qwen3.8-27b", "qwen3.8-27b-draft" }, try ids(ctx, style, "qwen", &.{}));
        const llama = try ids(ctx, style, "3b", &.{});
        try std.testing.expect(llama.len > 0);
        try std.testing.expectEqualStrings("llama-3b", llama[0]);
        try Case.expectStringList(&.{}, try ids(ctx, style, "qwen", &.{ "--models", "llama-3b" }));
        try Case.expectStringList(&.{"analysis"}, try ids(ctx, style, "\u{feff}σχεδιο/rpd\u{202f}", &.{}));
        try Case.expectStringList(&.{ "qwen3.8-27b-draft", "qwen3.8-27b", "llama-3b", "analysis", "mistral-small-2603" }, try ids(ctx, style, "///", &.{}));
        const listing = try ctx.pi(try append(ctx, &table_base, &.{ "lab", "--model-search", style }), .{ .mock = false });
        try Case.expectLine(listing.stdout, "lab/qwen3.8-27b");
        try Case.expectLine(listing.stdout, "lab/analysis (ΣΧΕΔΙΟ) · rapid");
        try Case.expectLine(listing.stdout, "lab/mistral-small-2603 (Mistral Small 4)");
    }
}

fn catalogRejects(ctx: *Case) !void {
    const long = [_]u8{'A'} ** 257;
    for ([_][]const []const u8{
        &.{ "--model-search", "list" },
        &.{ "--model-search", "unknown", "--list-models" },
        &.{ "--model-search", "list", "--model-search", "scope", "--list-models" },
        &.{ "--list-models", "--mode", "rpc", "--model-search", "selector" },
        &.{ "--list-models", "--model-search", "list", "not-a-query" },
        &.{ "--list-models", &long, "--model-search", "selector" },
        &.{ "--list-models", "a " ** 17, "--model-search", "scope" },
    }) |args| {
        const out = try ctx.pi(try append(ctx, &.{"--offline"}, args), .{ .mock = false, .success = false });
        try std.testing.expectEqualStrings("", out.stdout);
    }
    for ([_][]const u8{
        "\"rank\":-1", "\"rank\":65536",          "\"rank\":1.5",          "\"rank\":\"2\"",
        "\"label\":7", "\"label\":\"row\\nend\"", "\"label\":\"\\u009b\"", "\"label\":\"\\u202e\"",
    }) |invalid| {
        try ctx.write("bad-model.json", try std.mem.concat(ctx.a, u8, &.{
            "{\"providers\":{\"local\":{\"baseUrl\":\"http://127.0.0.1:9/v1\",\"api\":\"openai-completions\",\"models\":[{\"id\":\"one\",\"name\":\"local\",",
            invalid,
            "}]}}}",
        }));
        const out = try ctx.pi(&.{ "--offline", "--models-file", "bad-model.json", "--list-models", "--model-search", "list" }, .{ .mock = false, .success = false });
        try std.testing.expectEqualStrings("", out.stdout);
    }
    try std.testing.expect(!(try ctx.exists("sessions")));
}

fn settingsGuards(ctx: *Case) !void {
    for ([_][]const u8{ "share", "bug", "trust" }) |name| {
        try ctx.write(try std.fmt.allocPrint(ctx.a, "agent/prompts/{s}.md", .{name}), "not a trusted action $1");
    }
    try ctx.answers(&.{});
    const out = try ctx.pi(&.{ "-i", "--no-session", "--read-only", "--tools", "read,write", "--auto-compact", "--context-window", "49152" }, .{
        .input = "/model local-review\n/thinking high\n/settings\n/trust approve\n" ++ "/share ignored\n/bug ignored\n/commands\n/quit\n",
    });
    for ([_][]const u8{
        "model=local-review provider=mock thinking=high", "tools=read read_only=true",
        "auto_compaction=true context_window=49152",      "Project resources: ignored.",
        "Trust is not saved.",                            "No Markdown commands loaded.",
    }) |expected| try Case.contains(out.stdout, expected);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out.stdout, "Nothing was sent"));
}

fn keymap(ctx: *Case) !void {
    try ctx.write("keys.json", "{\"app.model.select\":[\"f2\",\"ctrl+p\"],\"app.model.cycleForward\":\"f9\",\"pi.reload\":[],\"tui.editor.cursorLeft\":\"ctrl+l\",\"tui.input.newLine\":[\"f5\",\"f3\"]}");
    const out = try ctx.pi(&.{ "-i", "--no-session", "--keybindings", "keys.json" }, .{
        .input = "/hotkeys\n/thinking next\n/tool-output\n/tool-output off\n/quit\n",
    });
    for ([_][]const u8{
        "f2 -> /model",          "ctrl+p -> /model",       "f9 -> /cycle-model", "Thinking (prompt guidance): minimal",
        "Tool output: expanded", "Tool output: collapsed",
    }) |expected| try Case.contains(out.stdout, expected);
    try Case.absent(out.stdout, "ctrl+r -> /reload");
    try Case.contains(out.stdout, "ctrl+l -> tui.editor.cursorLeft");
    try Case.contains(out.stdout, "f3 -> tui.input.newLine");
    try Case.contains(out.stdout, "f5 -> tui.input.newLine");
    for ([_][]const u8{
        "{\"app.tools.expand\":\"ctrl+c\"}",                          "{\"unknown\":\"ctrl+o\"}",
        "{\"app.model.select\":\"ctrl+r\",\"pi.reload\":\"ctrl+r\"}",
    }) |keys| {
        try ctx.write("keys.json", keys);
        _ = try ctx.pi(&.{ "-i", "--no-session", "--keybindings", "keys.json" }, .{ .input = "/quit\n", .success = false });
    }
}

fn effectiveMenuHotkeys(ctx: *Case) !void {
    try ctx.write("agent/keybindings.json",
        \\{"tui.select.confirm":"f2","tui.select.cancel":"f3","app.session.togglePath":"f4","app.tree.filter.userOnly":"f5","app.tree.filter.noTools":[],"app.models.reorderUp":"f6","app.models.save":"f7","app.thinking.save":"f8","app.interrupt":"f9"}
    );
    try ctx.write(".pi/keybindings.json", "{\"app.session.togglePath\":\"f12\"}");
    try ctx.answers(&.{});
    const out = try ctx.pi(&.{ "-i", "--no-session", "--keybindings", "agent/keybindings.json" }, .{
        .input = "/hotkeys\n/quit\n",
    });
    for ([_][]const u8{
        "Fullscreen on a supported terminal: default shortcuts (see active bindings below)",
        "List picker movement and extra confirm/cancel keys:",
        "f2 -> tui.select.confirm",
        "f3 -> tui.select.cancel",
        "Resume picker view:",
        "f4 -> app.session.togglePath",
        "ctrl+n -> app.session.toggleNamedFilter",
        "Session tree view:",
        "f5 -> app.tree.filter.userOnly",
        "Scoped model picker view:",
        "f6 -> app.models.reorderUp",
        "Profile-save shortcuts (confirmation still required):",
        "f7 -> app.models.save",
        "f8 -> app.thinking.save",
        "f9 -> app.interrupt",
    }) |evidence| try Case.contains(out.stdout, evidence);
    for ([_][]const u8{
        "ctrl+p -> app.session.togglePath",
        "ctrl+u -> app.tree.filter.userOnly",
        "alt+up -> app.models.reorderUp",
        "app.tree.filter.noTools",
        "f12 -> app.session.togglePath",
    }) |unavailable| try Case.absent(out.stdout, unavailable);
    try std.testing.expect(!(try ctx.exists("sessions")));
}
