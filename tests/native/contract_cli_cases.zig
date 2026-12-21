//! Entrypoint checks against captured pinned Pi contracts and test fixtures.
const std = @import("std");
const Case = @import("case.zig");

pub const cases = .{
    .{ "test_pinned_pi_cli_options_parse_with_help_without_running_providers", options },
    .{ "test_offline_session_reads_reject_an_explicit_title_write", offlineReadNameConflict },
    .{ "test_option_arguments_never_swallow_short_restrictions", guardedArgs },
    .{ "test_queue_cannot_cross_session_or_run_past_turn_limit", queueLimit },
    .{ "test_idle_queues_modes_and_clear_are_not_noops", queues },
    .{ "test_rpc_startup_modes_control_real_batches_and_keep_project_and_live_overrides_scoped", configuredQueues },
    .{ "test_rpc_discovery_and_thinking_state", discovery },
    .{ "test_prompt_template_unicode_boundaries_and_empty_values_from_pi", templates },
    .{ "test_markdown_commands_trust_precedence_and_arguments", markdown },
    .{ "test_no_prompt_templates_keeps_first_legacy_sibling_prompt_offline", legacySiblingPrompts },
    .{ "test_skill_root_flat_markdown_and_scoped_ignore_files", skillScopes },
    .{ "test_exhausted_mock_provider_is_not_a_successful_completion", noReply },
    .{ "test_repeated_text_attachments_have_a_combined_limit", attachments },
};

fn wordOrDash(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-';
}

fn literalHelp(output: []const u8, label: []const u8) bool {
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, output, pos, label)) |i| {
        pos = i + label.len;
        if (i > 0 and wordOrDash(output[i - 1])) continue;
        if (pos != output.len and wordOrDash(output[pos])) continue;
        return true;
    }
    return false;
}

fn options(ctx: *Case) !void {
    const pin = try ctx.parse(@embedFile("cli-contract-pin"));
    const accepted = (try Case.field(pin, "accepted")).object;
    const refused = (try Case.field(pin, "rejected")).array.items;
    try std.testing.expectEqual(@as(usize, 56), accepted.count());
    try std.testing.expectEqual(@as(usize, 2), refused.len);
    try std.testing.expectEqualStrings("--extension", try Case.jsonText(refused[0]));
    try std.testing.expectEqualStrings("-e", try Case.jsonText(refused[1]));
    for (refused) |value| try std.testing.expect(!accepted.contains(try Case.jsonText(value)));
    for (accepted.keys(), accepted.values()) |key, value| {
        const argv: []const []const u8 = if (value == .null) &.{ "--help", key } else &.{ "--help", key, try Case.jsonText(value) };
        const result = try ctx.pi(argv, .{ .mock = false });
        if (!literalHelp(result.stdout, key)) {
            std.debug.print("no standalone help option {s}\n", .{key});
            return error.MissingHelpOption;
        }
        try Case.absent(result.stdout, "dummy-value-not-a-credential");
        try Case.absent(result.stderr, "dummy-value-not-a-credential");
    }
    for (refused) |value| {
        const failed = try ctx.pi(&.{ "--help", try Case.jsonText(value), "ignored.ts" }, .{ .mock = false, .success = false });
        try Case.contains(failed.stderr, "ExtensionRuntimeUnavailable");
    }
    var it = ctx.dir.iterate();
    while (try it.next(ctx.io)) |entry| try std.testing.expect(!std.mem.endsWith(u8, entry.name, ".jsonl"));
}

fn offlineReadNameConflict(ctx: *Case) !void {
    const missing = "missing-local-inspection.jsonl";
    const title = "Fictional replacement";
    try ctx.answers(&.{});
    for ([_][]const u8{ "--view-session", "--list-branches", "--session-stats" }) |mode| {
        for ([_][]const u8{ "--name", "-n" }) |flag| {
            const refused = try ctx.pi(&.{ mode, missing, flag, title }, .{ .success = false });
            try Case.contains(refused.stderr, "ConflictingSessions");
            try Case.absent(refused.stderr, "FileNotFound");
            try std.testing.expectEqualStrings("", refused.stdout);
        }
    }
    try std.testing.expect(!(try ctx.exists(missing)));

    const path = "owned-local-inspection.jsonl";
    const archive =
        \\{ "type": "header", "id": "offline-inspection", "cwd": ".", "tipId": "fixture-root", "name": "Unchanged title" }
        \\{ "type": "message", "id": "fixture-root", "parentId": null, "role": "user", "content": "Fictional ordinary inspection." }
        \\
    ;
    try ctx.write(path, archive);
    const shown = try ctx.pi(&.{ "--view-session", path }, .{});
    try Case.contains(shown.stdout, "Fictional ordinary inspection.");
    const branches = try ctx.pi(&.{ "--list-branches", path }, .{});
    try Case.contains(branches.stdout, "fixture-root");
    const stats = try ctx.pi(&.{ "--session-stats", path }, .{});
    try Case.contains(stats.stdout, "Whole file");
    try std.testing.expectEqualStrings(archive, try ctx.read(path));

    const help = try ctx.pi(&.{"--help"}, .{});
    const with_help = try ctx.pi(&.{ "--view-session", missing, "--name", title, "--version", "--help" }, .{});
    try std.testing.expectEqualStrings(help.stdout, with_help.stdout);
    const version = try ctx.pi(&.{"--version"}, .{});
    const with_version = try ctx.pi(&.{ "--session-stats", missing, "-n", title, "--version" }, .{});
    try std.testing.expectEqualStrings(version.stdout, with_version.stdout);
}

fn guardedArgs(ctx: *Case) !void {
    try ctx.write("answers.json",
        \\[{"content":"unsafe","tool_calls":[{"name":"write","id":"never","arguments":{"path":"unexpected","content":"no"}}]},{"content":"ok"}]
    );
    for ([_][]const []const u8{
        &.{ "--name", "-nt" },                 &.{ "-n", "-nbt" },               &.{ "--system-prompt", "-nc" },
        &.{ "--append-system-prompt", "-na" }, &.{ "--exclude-tools", "-nt" },   &.{ "--tools", "read", "-t", "*" },
        &.{ "--exclude-tools", "wrtie" },      &.{ "--api-key", "-nt" },         &.{ "--name", "-xt" },
        &.{ "-e", "unread.ts" },               &.{ "--extension", "unread.ts" }, &.{ "-p", "---no-tools" },
    }) |args| {
        const argv = try std.mem.concat(ctx.a, []const u8, &.{ &.{"--no-session"}, args, &.{ "-p", "test" } });
        const run = try ctx.pi(argv, .{ .success = false });
        try std.testing.expect(!(try ctx.exists("unexpected")));
        try Case.absent(run.stdout, "unsafe");
        if (Case.eql(args[0], "-e") or Case.eql(args[0], "--extension"))
            try Case.contains(run.stderr, "ExtensionRuntimeUnavailable");
    }
    try ctx.write("answers.json", "[{\"content\":\"checked\",\"expect\":{\"tools\":[\"read\",\"edit\"],\"last_contains\":\"front matter\"}}]");
    const ok = try ctx.pi(&.{
        "--no-session", "--tools",                      "-bash", "-xt", "write", "--exclude-tools", "grep",
        "-p",           "---\nfront matter\n---\ntext",
    }, .{});
    try std.testing.expectEqualStrings("checked", std.mem.trim(u8, ok.stdout, " \t\r\n"));
}

fn queueLimit(ctx: *Case) !void {
    const messages = try ctx.rpc(
        \\{"type":"follow_up","message":"defer"}
        \\{"type":"new_session"}
        \\{"type":"prompt","message":"first"}
        \\{"type":"get_queue"}
        \\{"type":"get_messages"}
        \\
    , &.{ "--no-session", "--max-turns", "1" });
    try std.testing.expect(messages.len >= 4);
    try std.testing.expectEqualStrings("PendingMessages", try Case.text(messages[1], "error"));
    const ended = try ctx.pick(messages, "type", "agent_end");
    try std.testing.expect((try ctx.pick(ended, "error", "TurnLimit")).len != 0);
    try ctx.expectJson("[\"defer\"]", try Case.field(try Case.data(messages[messages.len - 2]), "followUp"));
    try std.testing.expectEqual(@as(usize, 2), try Case.count(try Case.data(messages[messages.len - 1]), "messages"));
}

fn queues(ctx: *Case) !void {
    const messages = try ctx.rpc(
        \\{"type":"steer","message":"s1"}
        \\{"type":"follow_up","message":"f1"}
        \\{"type":"steer","message":"s2"}
        \\{"type":"get_state"}
        \\{"type":"set_steering_mode","mode":"all"}
        \\{"type":"set_follow_up_mode","mode":"invalid"}
        \\{"type":"get_state"}
        \\{"type":"clear_queue"}
        \\{"type":"get_queue"}
        \\{"type":"get_state"}
        \\
    , &.{"--no-session"});
    try std.testing.expectEqual(@as(usize, 10), messages.len);
    try std.testing.expectEqualStrings("queued", try Case.text(try Case.data(messages[0]), "disposition"));
    try std.testing.expectEqual(@as(i64, 3), try Case.number(try Case.data(messages[3]), "pendingMessageCount"));
    try std.testing.expect(!(try Case.truth(messages[5], "success")));
    const chosen = try Case.data(messages[6]);
    try std.testing.expectEqualStrings("all", try Case.text(chosen, "steeringMode"));
    try std.testing.expectEqualStrings("one-at-a-time", try Case.text(chosen, "followUpMode"));
    try ctx.expectJson("{\"steering\":[\"s1\",\"s2\"],\"followUp\":[\"f1\"]}", try Case.data(messages[7]));
    try ctx.expectJson("{\"steering\":[],\"followUp\":[]}", try Case.data(messages[8]));
    try std.testing.expectEqual(@as(i64, 0), try Case.number(try Case.data(messages[9]), "pendingMessageCount"));
}

fn configuredQueues(ctx: *Case) !void {
    const t = std.testing;
    const profile =
        \\{"steeringMode":"one-at-a-time","followUpMode":"all","queueMode":"all"}
    ;
    try ctx.write("agent/settings.json", profile);
    try ctx.write(".pi/settings.json",
        \\{"steeringMode":"all","followUpMode":"one-at-a-time"}
    );
    const rows = try ctx.rpc(
        \\{"type":"get_state"}
        \\{"type":"follow_up","message":"first"}
        \\{"type":"follow_up","message":"second"}
        \\{"type":"prompt","message":"start"}
        \\{"type":"get_queue"}
        \\{"type":"get_messages"}
        \\{"type":"set_follow_up_mode","mode":"one-at-a-time"}
        \\{"type":"get_state"}
        \\
    , &.{ "--approve", "--no-session", "--max-turns", "2" });
    try t.expect(rows.len >= 8);
    const initial = try Case.data(rows[0]);
    try t.expectEqualStrings("one-at-a-time", try Case.text(initial, "steeringMode"));
    try t.expectEqualStrings("all", try Case.text(initial, "followUpMode"));
    // Two turns suffice only if both follow-ups are delivered together.
    try ctx.expectJson("{\"steering\":[],\"followUp\":[]}", try Case.data(rows[rows.len - 4]));
    const history = try Case.data(rows[rows.len - 3]);
    try t.expectEqual(@as(usize, 5), try Case.count(history, "messages"));
    try t.expect(try Case.truth(rows[rows.len - 2], "success"));
    try t.expectEqualStrings("one-at-a-time", try Case.text(try Case.data(rows[rows.len - 1]), "followUpMode"));
    try t.expectEqualStrings(profile, try ctx.read("agent/settings.json"));

    const fresh = try ctx.rpc("{\"type\":\"get_state\"}\n", &.{ "--no-session", "--no-approve" });
    try t.expectEqual(@as(usize, 1), fresh.len);
    try t.expectEqualStrings("all", try Case.text(try Case.data(fresh[0]), "followUpMode"));
    try ctx.write("agent/settings.json", "{\"queueMode\":\"all\"}");
    const migrated = try ctx.rpc("{\"type\":\"get_state\"}\n", &.{"--no-session"});
    try t.expectEqual(@as(usize, 1), migrated.len);
    try t.expectEqualStrings("all", try Case.text(try Case.data(migrated[0]), "steeringMode"));
    try t.expectEqualStrings("one-at-a-time", try Case.text(try Case.data(migrated[0]), "followUpMode"));

    try ctx.write("agent/settings.json", "{\"steeringMode\":\"bad\"}");
    const rejected = try ctx.pi(&.{ "--mode", "rpc", "--no-session" }, .{ .success = false, .input = "{\"type\":\"get_state\"}\n" });
    try t.expectEqualStrings("", rejected.stdout);
    try Case.contains(rejected.stderr, "InvalidQueueMode");
    try t.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn discovery(ctx: *Case) !void {
    try ctx.write("agent/prompts/user.md", "global $1");
    try ctx.write(".pi/prompts/demo.md", "project $1");
    try ctx.write("review.md", "---\ndescription: check this\n---\ncheck: $1");
    try ctx.write("notes/SKILL.md", "---\nname: quick\n---\nRead first.");
    const stream = try ctx.rpc(
        \\{"type":"get_commands"}
        \\{"type":"set_thinking_level","level":"medium"}
        \\{"type":"get_state"}
        \\{"type":"cycle_thinking_level"}
        \\{"type":"reload"}
        \\{"type":"get_commands"}
        \\{"type":"get_available_thinking_levels"}
        \\{"type":"set_thinking_level","level":"impossible"}
        \\{"type":"get_state"}
        \\{"type":"prompt","message":"/review one"}
        \\{"type":"prompt","message":"/skill:missing"}
        \\{"type":"prompt","message":"/skill:quick details"}
        \\
    , &.{
        "--approve",         "--no-prompt-templates", "--no-skills", "--no-context-files",
        "--prompt-template", "review.md",             "--skill",     "./notes",
        "--session",         "rpc.jsonl",
    });
    const replies = try ctx.pick(stream, "type", "response");
    try std.testing.expectEqual(@as(usize, 12), replies.len);
    const commands = try Case.field(try Case.data(replies[0]), "commands");
    try std.testing.expect(Case.jsonEqual(commands, try Case.field(try Case.data(replies[5]), "commands")));
    try std.testing.expectEqual(@as(usize, 2), commands.array.items.len);
    var seen = [_]bool{ false, false };
    for (commands.array.items) |item| {
        const name = try Case.text(item, "name");
        if (Case.eql(name, "review")) seen[0] = true else if (Case.eql(name, "skill:quick")) seen[1] = true;
        try std.testing.expectEqualStrings("temporary", try Case.text(try Case.field(item, "sourceInfo"), "scope"));
    }
    try std.testing.expect(seen[0] and seen[1]);
    try std.testing.expectEqualStrings("medium", try Case.text(try Case.data(replies[2]), "thinkingLevel"));
    try std.testing.expectEqualStrings("high", try Case.text(try Case.data(replies[3]), "level"));
    const choices = try Case.data(replies[6]);
    try std.testing.expectEqualStrings("prompt-guidance", try Case.text(choices, "mode"));
    var has_off = false;
    for ((try Case.field(choices, "levels")).array.items) |level| if (Case.eql(try Case.jsonText(level), "off")) {
        has_off = true;
    };
    try std.testing.expect(has_off);
    try std.testing.expect(!(try Case.truth(replies[7], "success")));
    try std.testing.expectEqualStrings("high", try Case.text(try Case.data(replies[8]), "thinkingLevel"));
    try std.testing.expect(!(try Case.truth(replies[10], "success")));
    const rows = try ctx.jsonLines(try ctx.read("rpc.jsonl"));
    try std.testing.expectEqual(@as(usize, 5), rows.len);
    try std.testing.expectEqualStrings("check: one", try Case.text(rows[1], "content"));
    try Case.contains(try Case.text(rows[3], "content"), "Read first.");
}

fn templates(ctx: *Case) !void {
    try ctx.write("agent/prompts/review.md", "Review $2. Focus: ${1:-correctness}.");
    try ctx.write("agent/prompts/arg-test.md", "- arg1: $1\n- rest: ${@:2}");
    try ctx.write("agent/prompts/local-only.md", "intro\n/login\u{00a0}fake-private-value");
    const expected = [_][]const u8{
        "Review src/index.ts. Focus: correctness.",              "Review src/index.ts. Focus: correctness.",
        "- arg1: label-2\n- rest: Here is some description #2.", "- arg1: label-2\n- rest: ",
        "Review src/index.ts. Focus: correctness.",
        "Review λ.ts. Focus: one\u{00a0}two.",
    };
    const inputs = [_][]const u8{
        "/review \"\" src/index.ts",                         "/review '' src/index.ts",
        "/arg-test label-2\n\nHere is some description #2.", "/arg-test\nlabel-2",
        "/review\u{3000}''\u{00a0}src/index.ts",
        "/review\u{202f}\"one\u{00a0}two\"\u{feff}λ.ts",
    };
    var stream = std.Io.Writer.Allocating.init(ctx.a);
    defer stream.deinit();
    for (inputs) |prompt| {
        try stream.writer.writeAll(try std.json.Stringify.valueAlloc(ctx.a, .{ .type = "prompt", .message = prompt }, .{}));
        try stream.writer.writeByte('\n');
    }
    for ([_][]const u8{ "/local-only", "\u{feff}/login\u{1680}fake-private-value", "first\u{2028} /Login\u{3000}fake-private-value" }) |message| {
        try stream.writer.writeAll(try std.json.Stringify.valueAlloc(ctx.a, .{ .type = "follow_up", .message = message }, .{}));
        try stream.writer.writeByte('\n');
    }
    try stream.writer.writeAll("{\"type\":\"get_state\"}\n");
    const replies = [_][]const u8{"ok"} ** expected.len;
    try ctx.answers(&replies);
    const out = try ctx.rpc(stream.written(), &.{ "--no-tools", "--no-approve", "--session", "templates.jsonl" });
    const responses = try ctx.pick(out, "type", "response");
    try std.testing.expectEqual(@as(usize, 10), responses.len);
    for (responses[0..expected.len]) |row| try std.testing.expect(try Case.truth(row, "success"));
    for (responses[expected.len..][0..3]) |row|
        try std.testing.expectEqualStrings("LoginCommandInPrompt", try Case.text(row, "error"));
    try std.testing.expectEqual(@as(i64, 0), try Case.number(try Case.data(responses[9]), "pendingMessageCount"));
    try ctx.expectUsers("templates.jsonl", &expected);
    try Case.absent(try std.json.Stringify.valueAlloc(ctx.a, out, .{}), "fake-private-value");
    try Case.absent(try ctx.read("templates.jsonl"), "fake-private-value");
}

fn markdown(ctx: *Case) !void {
    try ctx.write("agent/prompts/demo.md", "---\ndescription: 'user template'\n---\nglobal $1");
    try ctx.write(".pi/prompts/demo.md", "---\ndescription: project template\n---\nlocal $1|${2:-fallback}|${@:2:2}|$@");
    try ctx.write(".pi/prompts/quit.md", "should not override");
    try ctx.write(".agents/skills/nested/sample/SKILL.md", "---\nname: chosen\ndescription: sample skill\ndisable-model-invocation: true\n---\nDo the thing.");
    _ = try ctx.pi(&.{ "--session", "user.jsonl", "-p", "/demo 'two words'" }, .{});
    try ctx.expectUsers("user.jsonl", &.{"global two words"});
    _ = try ctx.pi(&.{ "--no-approve", "--prompt-template", "demo", "-p", "--session", "legacy.jsonl" }, .{});
    try ctx.expectUsers("legacy.jsonl", &.{"global "});
    _ = try ctx.pi(&.{ "--interactive", "--approve", "--session", "local.jsonl" }, .{
        .input = "/demo \"one two\" three four five\n/reload\n/demo 'one two'\n/skill:chosen extra context\n/quit\n",
    });
    const rows = try ctx.jsonLines(try ctx.read("local.jsonl"));
    try std.testing.expectEqual(@as(usize, 7), rows.len);
    try std.testing.expectEqualStrings("local one two|three|three four|one two three four five", try Case.text(rows[1], "content"));
    try std.testing.expectEqualStrings("local one two|fallback||one two", try Case.text(rows[3], "content"));
    const skill = try Case.text(rows[5], "content");
    try Case.contains(skill, "name=\"chosen\"");
    try Case.contains(skill, "Do the thing.");
    try Case.absent(skill, "disable-model-invocation");
    try std.testing.expect(std.mem.endsWith(u8, skill, "extra context"));
    _ = try ctx.pi(&.{ "--no-approve", "--no-session", "-p", "/skill:chosen" }, .{ .success = false });
}

fn legacySiblingPrompts(ctx: *Case) !void {
    const t = std.testing;
    const get_commands = "{\"type\":\"get_commands\"}\n";
    try ctx.makeDir("child");
    try ctx.write("agent/prompts/case-ambient.md", "---\ndescription: automatic profile prompt\n---\nautomatic body");
    try ctx.write("z-first/owned-review.md", "---\ndescription: first sibling prompt\n---\nfirst sibling body $1");
    try ctx.write("a-second/owned-review.md", "---\ndescription: later sibling prompt\n---\na later sibling body $1");
    try ctx.write("a-second/second-only.md", "---\ndescription: second sibling control\n---\nsecond-only body");

    const ambient = try ctx.pi(&.{ "--mode", "rpc", "--no-session", "--no-tools", "--no-approve" }, .{ .cwd = "child", .input = get_commands });
    const ambient_rows = try ctx.jsonLines(ambient.stdout);
    try t.expectEqual(@as(usize, 1), ambient_rows.len);
    try t.expect(try Case.truth(ambient_rows[0], "success"));
    const automatic = try Case.field(try Case.data(ambient_rows[0]), "commands");
    try t.expectEqual(@as(usize, 1), automatic.array.items.len);
    try t.expectEqualStrings("case-ambient", try Case.text(automatic.array.items[0], "name"));

    const first = try ctx.path("z-first");
    const later = try ctx.path("a-second");
    const listed = try ctx.pi(&.{
        "--mode",
        "rpc",
        "--no-session",
        "--no-tools",
        "--no-approve",
        "-np",
        "--prompt-template",
        first,
        "--prompt-template",
        later,
    }, .{ .cwd = "child", .input = get_commands });
    const rows = try ctx.jsonLines(listed.stdout);
    try t.expectEqual(@as(usize, 1), rows.len);
    try t.expect(try Case.truth(rows[0], "success"));
    const commands = try Case.field(try Case.data(rows[0]), "commands");
    try t.expectEqual(@as(usize, 2), commands.array.items.len);
    const winner = commands.array.items[0];
    try t.expectEqualStrings("owned-review", try Case.text(winner, "name"));
    try t.expectEqualStrings("prompt", try Case.text(winner, "source"));
    try t.expectEqualStrings("first sibling prompt", try Case.text(winner, "description"));
    const winner_source = try Case.field(winner, "sourceInfo");
    try t.expectEqualStrings("temporary", try Case.text(winner_source, "scope"));
    try t.expectEqualStrings(try ctx.path("z-first" ++ std.fs.path.sep_str ++ "owned-review.md"), try Case.text(winner_source, "path"));
    const second = commands.array.items[1];
    try t.expectEqualStrings("second-only", try Case.text(second, "name"));
    const second_source = try Case.field(second, "sourceInfo");
    try t.expectEqualStrings("temporary", try Case.text(second_source, "scope"));
    try t.expectEqualStrings(try ctx.path("a-second" ++ std.fs.path.sep_str ++ "second-only.md"), try Case.text(second_source, "path"));

    const reply = "fictional legacy prompt reply";
    try ctx.answers(&.{reply});
    const archive = "child/legacy-prompt-winner.jsonl";
    const invoked = try ctx.pi(&.{
        "--no-tools",
        "--no-approve",
        "-np",
        "--prompt-template",
        first,
        "--prompt-template",
        later,
        "--session",
        try ctx.path(archive),
        "-p",
        "/owned-review chosen",
    }, .{ .cwd = "child" });
    try Case.contains(invoked.stdout, reply);
    try ctx.expectUsers(archive, &.{"first sibling body chosen"});
}

fn skillScopes(ctx: *Case) !void {
    const root = ".agents/skills/";
    for ([_][]const u8{
        "hidden", "one/both",        "two/both", "nested/drop", "nested/deeper/drop", "nested/keep",
        "inside", "inside/examples", "normal",   "blocked",
    }) |name| {
        const label = try std.mem.replaceOwned(u8, ctx.a, name, "/", "-");
        try ctx.write(try std.fmt.allocPrint(ctx.a, "{s}{s}/SKILL.md", .{ root, name }), try std.fmt.allocPrint(ctx.a, "---\nname: {s}\ndescription: {s}\n---\nfixture", .{ label, name }));
    }
    for ([_][]const u8{ "flat", "other", "ignored1", "ignored2", "ignored3" }) |name| {
        try ctx.write(try std.fmt.allocPrint(ctx.a, "{s}{s}.md", .{ root, name }), try std.fmt.allocPrint(ctx.a, "---\ndescription: {s}\n---\nflat body {s}", .{ name, name }));
    }
    try ctx.write(root ++ "README.md", "just documentation");
    try ctx.write(root ++ "nested/extra.md", "---\ndescription: nested arbitrary markdown\n---\nnot a skill");
    try ctx.write(root ++ ".gitignore", "# comment\n/hidden/\nnested/**/drop/\nignored[12].md\nother.md\n");
    try ctx.write(root ++ ".ignore", "blocked/SKILL.md\n!other.md\n");
    try ctx.write(root ++ ".fdignore", "/ignored3.md\n");
    try ctx.write(root ++ "one/.ignore", "both/\n");
    const command = "{\"type\":\"get_commands\"}\n";
    const names = [_][]const u8{ "skill:flat", "skill:other", "skill:two-both", "skill:nested-keep", "skill:inside", "skill:normal" };
    for ([_][]const []const u8{
        &.{ "--no-session", "--approve" },
        &.{ "--no-session", "--no-skills", "--skill", try ctx.path(".agents/skills") },
    }) |flags| {
        const result = try ctx.rpc(command, flags);
        try std.testing.expectEqual(@as(usize, 1), result.len);
        const found = (try Case.field(try Case.data(result[0]), "commands")).array.items;
        try std.testing.expectEqual(names.len, found.len);
        for (names) |name| try std.testing.expectEqual(@as(usize, 1), (try ctx.pick(found, "name", name)).len);
    }
    _ = try ctx.pi(&.{ "--approve", "--session", "flat.jsonl", "-p", "/skill:flat" }, .{});
    const messages = try ctx.jsonLines(try ctx.read("flat.jsonl"));
    try Case.contains(try Case.text(messages[1], "content"), "flat body flat");
    const disabled = try ctx.rpc(command, &.{"--no-session"});
    try std.testing.expectEqual(@as(usize, 1), disabled.len);
    try std.testing.expectEqual(@as(usize, 0), try Case.count(try Case.data(disabled[0]), "commands"));
    const too_long = try ctx.a.alloc(u8, 256 * 1024 + 1);
    @memset(too_long, 'x');
    try ctx.write(root ++ ".ignore", too_long);
    _ = try ctx.pi(&.{ "--approve", "-p", "never" }, .{ .success = false });
}

fn noReply(ctx: *Case) !void {
    try ctx.answers(&.{});
    _ = try ctx.pi(&.{ "--no-session", "-p", "hello" }, .{ .success = false });
}

fn attachments(ctx: *Case) !void {
    const big = try ctx.a.alloc(u8, 2 * 1024 * 1024);
    @memset(big, 'x');
    try ctx.write("big.txt", big);
    const out = try ctx.pi(&.{ "-p", "check", "@big.txt", "@big.txt", "@big.txt", "@big.txt" }, .{ .success = false });
    try Case.contains(out.stderr, "PromptTooLarge");
    try std.testing.expectEqualStrings("", out.stdout);
    try std.testing.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}
