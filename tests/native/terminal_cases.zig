//! Native cases ported from the same named legacy black-box scenarios.
const std = @import("std");
const builtin = @import("builtin");
const Case = @import("case.zig");
const terminal = if (builtin.os.tag == .windows) @import("windows_pty.zig") else @import("posix_pty.zig");
const tail = @import("tail.zig");
const Endpoint = @import("loopback.zig");

pub const cases = .{
    .{ "test_fullscreen_and_truecolor_are_interactive_only", truecolor },
    .{ "test_fullscreen_editor_keyboard_history_paste_and_terminal_restore", rawEditor },
    .{ "test_fullscreen_ctrl_c_discards_stalled_stream_and_restores_input", cancelStream },
    .{ "test_keymap_theme_and_prompt_reload_commit_together", reloadAtomic },
    .{ "test_fullscreen_presentation_reloads_with_other_resources", presentationReload },
    .{ "test_fullscreen_profile_keymap_is_local_and_explicit_override_wins", profileKeymap },
    .{ "test_fullscreen_tail_keeps_every_chunk_and_rejects_runaway_output", tail.replay },
    .{ "test_fullscreen_pty_already_exited_child_retains_last_bytes", posixExitedTail },
    .{ "test_windows_fullscreen_console_uses_unicode_without_changing_code_pages", conptyUnicode },
    .{ "test_fullscreen_command_suggestions_complete_without_immediate_dispatch", suggestions },
    .{ "test_fullscreen_autocomplete_visible_limit_is_only_presentation", viewportLimits },
    .{ "test_fullscreen_skill_completion_is_independent_of_explicit_invocation", skillCompletion },
    .{ "test_fullscreen_settings_apply_to_later_turns_only_and_do_not_persist", settings },
    .{ "test_fullscreen_quiet_startup_only_hides_startup_output", quietStartup },
    .{ "test_fullscreen_cluster_movement_and_delete_preserve_exact_utf8", unicodeClusters },
    .{ "test_fullscreen_status_reports_active_ancestry_and_not_just_tree_totals", activeAncestry },
    .{ "test_fullscreen_tree_filters_select_original_turns_across_branches", branches },
    .{ "test_fullscreen_tree_starts_with_the_configured_label_filter", configuredTree },
    .{ "test_fullscreen_tree_folds_active_branch_before_selecting_a_sibling", folding },
    .{ "test_fullscreen_multiline_navigation_sends_one_literal_turn", multiline },
    .{ "test_fullscreen_resume_at_startup_filters_without_submitting_typed_or_pasted_text", resumePaste },
    .{ "test_fullscreen_resume_toggles_named_path_and_literal_match_order", resumeOrder },
    .{ "test_fullscreen_pickers_model_tree_fork_draft_and_saved_session", allPickers },
};

fn run(ctx: *Case, keys: []const u8, resume_mode: bool) ![]const u8 {
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const result = try terminal.run(ctx, .{ .keys = keys, .resume_mode = resume_mode });
    if (result.term != .exited or result.term.exited != 0) {
        var log: [4096]u8 = undefined;
        std.debug.print("terminal exited with {any}: {s}\n", .{
            result.term, Case.escapeExcerpt(result.output[result.output.len -| 1024..], &log),
        });
        return error.TerminalUnexpectedExit;
    }
    return result.output;
}

fn posixExitedTail(ctx: *Case) !void {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    try terminal.testAlreadyExited(ctx);
}

fn conptyUnicode(ctx: *Case) !void {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    try ctx.answers(&.{ "reply-λ", "reply-two" });
    const output = try run(ctx, "aé🙂界c\x1b[Db\r\x1b[A!\r/quit\r", false);
    try ctx.expectUsers("windows.jsonl", &.{ "aé🙂界bc", "aé🙂界bc!" });
    try Case.contains(output, "reply-λ");
    try Case.contains(output, "\x1b[?1049l");
}

fn suggestions(ctx: *Case) !void {
    try ctx.write("agent/prompts/flavor-a.md", "First $1");
    try ctx.write("agent/prompts/flavor-b.md", "Second $1");
    _ = try run(ctx, "/flav\t\x1b[B\rjuice\r" ++ "/lo\t\x1b[B\r\x03" ++ "/quit\r", false);
    try ctx.expectUsers("windows.jsonl", &.{"Second juice"});
}

fn startupOutput(ctx: *Case, flags: []const []const u8) ![]const u8 {
    const result = try terminal.run(ctx, .{ .keys = "/quit\r", .no_session = true, .flags = flags });
    if (result.term != .exited or result.term.exited != 0) return error.TerminalUnexpectedExit;
    try Case.contains(result.output, "session entries");
    try Case.contains(result.output, "\x1b[?1049l");
    return result.output;
}

fn quietStartup(ctx: *Case) !void {
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.answers(&.{"offline startup fixture reply"});
    const banner = "pi (pi-zig)";
    const hints = "Commands: /help";
    const details = "  context=";
    const ordinary = try startupOutput(ctx, &.{});
    for ([_][]const u8{ banner, hints, details }) |marker| try Case.contains(ordinary, marker);

    const profile = "{\"quietStartup\":\"header\"}";
    try ctx.write("agent/settings.json", profile);
    try ctx.write(".pi/settings.json", "{\"quietStartup\":true}");
    const untrusted = try startupOutput(ctx, &.{});
    try Case.contains(untrusted, banner);
    try Case.contains(untrusted, hints);
    try Case.absent(untrusted, details);

    const quiet = try startupOutput(ctx, &.{"--approve"});
    for ([_][]const u8{ banner, hints, details }) |marker| try Case.absent(quiet, marker);
    const verbose = try startupOutput(ctx, &.{ "--approve", "--verbose" });
    for ([_][]const u8{ banner, hints, details }) |marker| try Case.contains(verbose, marker);
    const printed = try ctx.pi(&.{ "--approve", "--no-session", "--no-tools", "-p", "fixture prompt" }, .{});
    try Case.expectLine(printed.stdout, "offline startup fixture reply");
    for ([_][]const u8{ banner, hints, details }) |marker| try Case.absent(printed.stdout, marker);
    try std.testing.expectEqualStrings(profile, try ctx.read("agent/settings.json"));
}

fn settings(ctx: *Case) !void {
    try ctx.answers(&.{"streamed-reply"});
    const output = try run(ctx, "/settings\rstr\rOn\r" ++ "/settings\rtool\rexp\r" ++ "/thinking\rmedium\r" ++
        "/theme\rlight\r" ++ "/scoped-models\r \x03" ++ "/settings\r\r" ++ "actual prompt\r/quit\r", false);
    for ([_][]const u8{ "Theme: light", "thinking=medium", "stream=true tool_output=true", "streamed-reply" }) |expected|
        try Case.contains(output, expected);
    try std.testing.expect(!(try ctx.exists("agent/settings.json")));
    try ctx.expectUsers("windows.jsonl", &.{"actual prompt"});
}

fn unicodeClusters(ctx: *Case) !void {
    _ = try run(ctx, "a👩🏽‍🔬b\x1b[D\x7f\r" ++ "e\u{0301}z\x01\x1b[C!\r" ++ "x🇬🇧\x7f\r/quit\r", false);
    try ctx.expectUsers("windows.jsonl", &.{ "ab", "e\u{0301}!z", "x" });
}

fn activeAncestry(ctx: *Case) !void {
    try ctx.answersValue(.{
        .{ .content = "one", .usage = .{ .input = 13, .output = 6 } },
        .{ .content = "two", .usage = .{ .input = 15, .output = 8 } },
    });
    const output = try run(ctx, "first\rsecond\r/tree m2\r/quit\r", false);
    for ([_][]const u8{ "session tokens=19", "session tokens=42", "active=2  ctx=19", "cost=?" }) |expected|
        try Case.contains(output, expected);
    try std.testing.expectEqual(@as(usize, 2), (try ctx.userMessages("windows.jsonl")).len);
}

fn message(ctx: *Case, text: []const u8) !Case.Json {
    var found: ?Case.Json = null;
    const rows = try ctx.jsonLines(try ctx.read("windows.jsonl"));
    for (rows) |row| {
        if (row != .object or !row.object.contains("role")) continue;
        const content = row.object.get("content") orelse continue;
        if (content == .string and Case.eql(content.string, text)) found = row;
    }
    return found orelse error.NoFixtureMessage;
}

fn property(ctx: *Case, text: []const u8, which: []const u8) ![]const u8 {
    return Case.jsonText(try Case.field(try message(ctx, text), which));
}

fn branches(ctx: *Case) !void {
    try ctx.answers(&.{ "root answer", "first", "other", "final" });
    _ = try run(ctx, "root\rleft\r/label m4 branch-one\r/tree m2\rright\r" ++ "/tree\r\x0c\r" ++ "last\r/quit\r", false);
    try std.testing.expectEqualStrings(try property(ctx, "first", "id"), try property(ctx, "last", "parentId"));
    try std.testing.expectEqualStrings(try property(ctx, "right", "parentId"), try property(ctx, "left", "parentId"));
}

fn folding(ctx: *Case) !void {
    try ctx.answers(&.{ "ack", "old", "new", "post-selection" });
    const output = try run(ctx, "root\rleft\r/tree m2\rright\r/tree\r" ++ "\x1b[D\x1b[D" ++ "\x1b[B\x1b[C\r" ++ "after\r/quit\r", false);
    try std.testing.expectEqualStrings(try property(ctx, "old", "id"), try property(ctx, "after", "parentId"));
    try std.testing.expectEqualStrings(try property(ctx, "left", "parentId"), try property(ctx, "right", "parentId"));
    try Case.contains(output, "Branch selected.");
}

fn multiline(ctx: *Case) !void {
    try ctx.answers(&.{ "first", "second" });
    const output = try run(ctx, "prior\r" ++ "/quit\x1b\rX\x1b\rabc" ++ "\x1b[A\x1b[A\x05!\r" ++ "drop\x1b\rme\x1b[A\x03" ++ "/quit\r", false);
    try ctx.expectUsers("windows.jsonl", &.{ "prior", "/quit!\nX\nabc" });
    if (comptime builtin.os.tag != .windows) {
        try Case.contains(output, ": abc");
        try Case.contains(output, "\x1b[2B");
    }
    try Case.contains(output, "\x1b[?1049l");
}

fn onlySession(ctx: *Case) ![]const u8 {
    const list = try ctx.sessionFiles();
    try std.testing.expectEqual(@as(usize, 1), list.len);
    return list[0];
}

const Snapshot = struct {
    paths: []const []const u8,
    data: []const []const u8,

    fn save(ctx: *Case) !Snapshot {
        const paths = try ctx.sessionFiles();
        const data = try ctx.a.alloc([]const u8, paths.len);
        for (data, paths) |*value, path| value.* = try ctx.read(path);
        return .{ .paths = paths, .data = data };
    }

    fn verify(s: Snapshot, ctx: *Case, except: ?[]const u8, exact: bool) !void {
        if (exact) try Case.expectStringList(s.paths, try ctx.sessionFiles());
        for (s.paths, s.data) |path, expected| {
            if (except) |target| if (Case.eql(target, path)) continue;
            try std.testing.expectEqualStrings(expected, try ctx.read(path));
        }
    }
};

fn resumePaste(ctx: *Case) !void {
    _ = try ctx.pi(&.{ "--name", "target-λ", "-p", "start" }, .{});
    const target = try onlySession(ctx);
    _ = try ctx.pi(&.{ "--name", "other", "-p", "wrong file" }, .{});
    const before = try Snapshot.save(ctx);
    const dismissed = try run(ctx, "\x03", true);
    try Case.contains(dismissed, "Resume a saved session");
    try before.verify(ctx, null, true);
    const output = try run(ctx, "\x1b[200~other\r/quit\r\x1b[201~" ++ "λ\ractual prompt\r/quit\r", true);
    try Case.contains(output, "Filter:");
    try Case.absent(output, "Resume number");
    try ctx.expectUsers(target, &.{ "start", "actual prompt" });
    try before.verify(ctx, target, true);
}

fn resumeOrder(ctx: *Case) !void {
    _ = try ctx.pi(&.{ "--name", "match-older", "-p", "target" }, .{});
    const target = try onlySession(ctx);
    _ = try ctx.pi(&.{ "--name", "another-match", "-p", "unrelated" }, .{});
    _ = try ctx.pi(&.{ "-p", "unnamed" }, .{});
    const before = try Snapshot.save(ctx);
    const output = try run(ctx, "\x0e\x10\x10match\x13\radded\r/quit\r", true);
    try Case.contains(output, "Ctrl+N named");
    try ctx.expectUsers(target, &.{ "target", "added" });
    try before.verify(ctx, target, false);
}

fn allPickers(ctx: *Case) !void {
    _ = try ctx.pi(&.{ "--name", "archived-turn", "-p", "previous" }, .{});
    try ctx.answers(&.{ "ack-one", "ack-two", "ack-draft", "ack-final" });
    const output = try run(ctx, "\x0cMocK\r" ++ "one\rsecond\r/tree\rone\r" ++ "/fork\rseco!\x7fnd\r revised\r" ++
        "/resume\rarchived-turn\rfinal\r/quit\r", false);
    try ctx.expectUsers("windows.jsonl", &.{ "one", "second" });
    const files = try ctx.sessionFiles();
    try std.testing.expectEqual(@as(usize, 2), files.len);
    const r = try ctx.userMessages(files[0]);
    const s = try ctx.userMessages(files[1]);
    const first: []const []const u8 = &.{ "one", "second revised" };
    const second: []const []const u8 = &.{ "previous", "final" };
    if (r.len == 2 and Case.eql(r[0], "one")) {
        try Case.expectStringList(first, r);
        try Case.expectStringList(second, s);
    } else {
        try Case.expectStringList(second, r);
        try Case.expectStringList(first, s);
    }
    for ([_][]const u8{ "Select model", "Branch selected", "Session resumed" }) |text|
        try Case.contains(output, text);
}

fn checkTerm(result: anytype) ![]const u8 {
    if (result.term != .exited or result.term.exited != 0) return error.TerminalUnexpectedExit;
    return result.output;
}

fn stripSgr(ctx: *Case, transcript: []const u8) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < transcript.len) {
        if (std.mem.startsWith(u8, transcript[i..], "\x1b[")) {
            var end = i + 2;
            while (end < transcript.len and (std.ascii.isDigit(transcript[end]) or transcript[end] == ';')) end += 1;
            if (end < transcript.len and transcript[end] == 'm') {
                i = end + 1;
                continue;
            }
        }
        try text.append(ctx.a, transcript[i]);
        i += 1;
    }
    return text.items;
}

fn truecolor(ctx: *Case) !void {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    try ctx.write("demo.json", "{\"name\":\"demo\",\"colors\":{" ++
        "\"accent\":\"#123456\",\"mdHeading\":\"#abc\",\"mdCode\":233,\"success\":\"okhsl(159 59% 67%)\"," ++
        "\"syntaxKeyword\":221,\"mdLink\":88,\"syntaxNumber\":\"#f50\"}}");
    // The terminal is private; marker is untrusted presentation data and is
    // never emitted to the outside console even if the fixture fails.
    try ctx.answers(&.{"# Example\r\n" ++ "\x60\x60\x60zig\nconst ok = 42;\n\x60\x60\x60\n[label](file:never)\x1b]52;bad\x07"});
    try ctx.env.put("TERM", "xterm-256color");
    for ([_]bool{ false, true }) |no_color| {
        if (no_color) try ctx.env.put("NO_COLOR", "1") else _ = ctx.env.orderedRemove("NO_COLOR");
        const out = try checkTerm(try terminal.run(ctx, .{
            .keys = "demo\r/quit\r",
            .no_session = true,
            .flags = &.{ "--theme", "demo.json", "--use-theme", "demo" },
        }));
        for ([_][]const u8{ "\x1b[?2004h", "\x1b[?2004l", "\x1b[?1049h", "\x1b[?1049l", "session entries" }) |required|
            try Case.contains(out, required);
        const plain = try stripSgr(ctx, out);
        try Case.contains(plain, "const ok = 42;");
        try Case.contains(plain, "[label](file:never)");
        try Case.absent(out, "\x1b]");
        for ([_][]const u8{
            "\x1b[38;2;18;52;86m", "\x1b[38;2;170;187;204m", "\x1b[38;5;233m",
            "\x1b[38;5;221mconst", "\x1b[38;5;88m[label]",   "\x1b[38;2;255;85;0m42",
        }) |style| {
            if (no_color) try Case.absent(out, style) else try Case.contains(out, style);
        }
    }
}

fn rawEditor(ctx: *Case) !void {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    try ctx.write("agent/prompts/demo.md", "expanded: $1");
    try ctx.write("keys.json", "{\"app.tools.expand\":\"f5\"}");
    try ctx.answers(&.{ "reply-0", "reply-1", "reply-2", "reply-3", "reply-4", "reply-5", "reply-6", "reply-7" });
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const out = try checkTerm(try terminal.run(ctx, .{
        .session = "tty.jsonl",
        .flags = &.{ "--keybindings", "keys.json" },
        .timeout_ms = 24000,
        .stages = &.{
            .{ .keys = "never-send\x03" },
            .{ .wait_for = .prompt, .keys = "ac\x1b[Db\x05\x17\x19 bad\x1f\r" },
            .{ .wait_for = .prompt, .keys = "\x1b[A!\r" },
            .{ .wait_for = .prompt, .keys = "/de\tvalue\r" },
            .{ .wait_for = .prompt, .keys = "\x1b[200~/quit\r\n/new\x1b[201~\r" },
            .{ .wait_for = .prompt, .keys = "left\x1b\rright\r" },
            .{ .wait_for = .prompt, .keys = "/login openai dummy-marker\r" },
            .{ .wait_for = .prompt, .keys = "\x1b[A?\r" },
            .{ .wait_for = .prompt, .keys = "\x12" },
            .{ .wait_for = .prompt, .keys = "\x10" },
            .{ .wait_for = .prompt, .keys = "\x1b[Z" },
            .{ .wait_for = .prompt, .keys = "\x1b[15~" },
            .{ .wait_for = .prompt, .keys = "\x1bp" },
            .{ .wait_for = .prompt, .keys = "\x04" },
        },
    }));
    try ctx.expectUsers("tty.jsonl", &.{ "abc", "abc!", "expanded: value", "/quit\n/new", "left\nright", "abc!?" });
    try Case.absent(out, "dummy-marker");
    for ([_][]const u8{
        "[hidden]",              "Reloaded:",   "/cycle-model previous", "Thinking (prompt guidance): minimal",
        "Tool output: expanded", "\x1b[?1049l",
    }) |marker| try Case.contains(out, marker);
}

fn cancelStream(ctx: *Case) !void {
    var gate: Endpoint.Gate = .{};
    const replies = [_]Endpoint.Reply{
        .{ .content_type = "text/event-stream", .body = "data: {\"choices\":[{\"delta\":{\"content\":\"tentative\"},\"finish_reason\":null}]}\r\n\r\n", .wait_gate = &gate, .gate_ms = 7000, .extra_length = 50 },
        .{ .content_type = "text/event-stream", .body = "data: {\"choices\":[{\"delta\":{\"content\":\"recovered\"},\"finish_reason\":\"stop\"}]}\r\n\r\ndata: [DONE]\r\n\r\n" },
    };
    var server: Endpoint = undefined;
    const url = try server.create(ctx, &replies);
    defer server.destroy();
    defer gate.release();
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    _ = try checkTerm(try terminal.run(ctx, .{
        .fixture_url = url,
        .force_stream = true,
        .timeout_ms = 22000,
        .stage_timeout_ms = 4000,
        .stages = &.{
            .{ .keys = "discard me\r" },
            .{ .wait_for = .{ .saw = "tentative" }, .keys = "\x03" },
            .{ .wait_for = .{ .saw = "Model request cancelled." }, .keys = "keep this\r", .release = &gate.released },
            .{ .wait_for = .{ .saw = "recovered" }, .keys = "/quit\r" },
        },
    }));
    const rows = try ctx.jsonLines(try ctx.read("windows.jsonl"));
    var contents: std.ArrayList([]const u8) = .empty;
    for (rows) |row| {
        if (row.object.get("content")) |txt| try contents.append(ctx.a, try Case.jsonText(txt));
    }
    try Case.expectStringList(&.{ "keep this", "recovered" }, contents.items);
    const seen = try server.finish();
    try std.testing.expectEqual(@as(usize, 2), seen.len);
    try std.testing.expect(!gate.expired.load(.acquire));
    try Case.absent(seen[1].bytes, "discard me");
    try Case.absent(seen[1].bytes, "tentative");
}

fn toolFixture(ctx: *Case, key: []const u8, color: []const u8) !Case.Json {
    const binding = try std.json.Stringify.valueAlloc(ctx.a, .{ .@"pi.help" = key }, .{});
    const config = try std.json.Stringify.valueAlloc(ctx.a, .{
        .name = "reloaded-custom",
        .colors = .{ .accent = color },
    }, .{});
    const data = try std.json.Stringify.valueAlloc(ctx.a, .{ .tool_calls = .{
        .{ .id = "one", .name = "write", .arguments = .{ .path = "keys.json", .content = binding } },
        .{ .id = "two", .name = "write", .arguments = .{ .path = "theme.json", .content = config } },
    } }, .{});
    return ctx.parse(data);
}

fn profileKeymap(ctx: *Case) !void {
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.answers(&.{"unused offline answer"});
    const profile = "\xef\xbb\xbf{\"pi.help\":\"f8\"}";
    try ctx.write("agent/keybindings.json", profile);
    try ctx.write(".pi/keybindings.json", "{\"pi.help\":\"f6\"}");
    const startup = try checkTerm(try terminal.run(ctx, .{
        .keys = "\x1b[19~/reload\r/hotkeys\r/quit\r",
        .flags = &.{"--approve"},
        .no_session = true,
    }));
    try Case.contains(startup, "Slash commands:");
    try Case.contains(startup, "f8 -> /help");
    try Case.absent(startup, "f6 -> /help");
    try Case.absent(startup, "f1 -> /help");
    try std.testing.expectEqualStrings(profile, try ctx.read("agent/keybindings.json"));

    try ctx.write("explicit-keys.json", "{\"pi.help\":\"f9\"}");
    const overridden = try ctx.pi(&.{ "-i", "--no-session", "--keybindings", "explicit-keys.json" }, .{
        .input = "/hotkeys\n/quit\n",
    });
    try Case.contains(overridden.stdout, "f9 -> /help");
    try Case.absent(overridden.stdout, "f8 -> /help");

    try ctx.write("agent/keybindings.json", "{\"pi.help\":\"not-a-native-key\"}");
    const fallback = try ctx.pi(&.{ "-i", "--no-session" }, .{ .input = "/hotkeys\n/quit\n" });
    try Case.contains(fallback.stdout, "Couldn't load profile keybindings.");
    try Case.contains(fallback.stdout, "f1 -> /help");
    const strict = try ctx.pi(&.{ "-i", "--no-session", "--keybindings", "agent/keybindings.json" }, .{
        .input = "/quit\n",
        .success = false,
    });
    try Case.contains(strict.stderr, "UnknownEditorKey");
}

fn presentationReload(ctx: *Case) !void {
    const skill = "reload-presentation-probe";
    const body = "Isolated presentation reload fixture body.";
    const old = "{\"enableSkillCommands\":false,\"autocompleteMaxVisible\":3,\"treeFilterMode\":\"no-tools\"}";
    const changed = "{\"enableSkillCommands\":true,\"autocompleteMaxVisible\":5,\"treeFilterMode\":\"labeled-only\"}";
    const valid_bindings = "{\"pi.help\":\"f8\"}";
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write("agent/settings.json", old);
    try ctx.write("keys.json", valid_bindings);
    try ctx.write("agent/skills/" ++ skill ++ "/SKILL.md", "---\ndescription: local presentation fixture\n---\n" ++ body);
    const invalid_partial = try std.json.Stringify.valueAlloc(ctx.a, .{ .tool_calls = .{
        .{ .id = "p1", .name = "write", .arguments = .{ .path = "agent/settings.json", .content = changed } },
        .{ .id = "p2", .name = "write", .arguments = .{ .path = "keys.json", .content = "{\"pi.help\":\"ctrl+c\"}" } },
    } }, .{});
    const valid_repair = try std.json.Stringify.valueAlloc(ctx.a, .{ .tool_calls = .{
        .{ .id = "p3", .name = "write", .arguments = .{ .path = "keys.json", .content = valid_bindings } },
    } }, .{});
    try ctx.answersValue([_]Case.Json{
        try ctx.parse(invalid_partial),
        try ctx.parse("{\"content\":\"changed on disk\"}"),
        try ctx.parse(valid_repair),
        try ctx.parse("{\"content\":\"bindings repaired\"}"),
        try ctx.parse("{\"content\":\"actual completed skill reply\"}"),
    });
    const incomplete = "/skill:reload-presentation\t\r";
    const output = try checkTerm(try terminal.run(ctx, .{
        .keys = incomplete ++ "update profile\r/reload\r/settings\r\r" ++ incomplete ++
            "repair keymap\r/reload\r/settings\r\r" ++ incomplete ++ "/quit\r",
        .flags = &.{ "--keybindings", "keys.json", "--tools", "read,write" },
    }));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, output, "UnknownSkill"));
    try Case.contains(output, "UnknownEditorKey");
    try Case.contains(output, "Reloaded:");
    try Case.contains(output, "autocomplete_rows=3 skill_completion=false tree_filter=no-tools");
    try Case.contains(output, "autocomplete_rows=5 skill_completion=true tree_filter=labeled-only");
    try Case.contains(output, "actual completed skill reply");
    try Case.contains(try ctx.read("windows.jsonl"), body);
    try std.testing.expectEqualStrings(changed, try ctx.read("agent/settings.json"));
}

fn reloadAtomic(ctx: *Case) !void {
    try ctx.write("keys.json", "{\"pi.help\":\"f8\"}");
    try ctx.write("theme.json", "{\"name\":\"original\",\"colors\":{\"accent\":\"#123\"}}");
    const reply = [_]Case.Json{
        try toolFixture(ctx, "f7", "invalid"),
        try ctx.parse("{\"content\":\"ok\"}"),
        try toolFixture(ctx, "ctrl+c", "#abc"),
        try ctx.parse("{\"content\":\"bad\"}"),
        try toolFixture(ctx, "f9", "#abc"),
        try ctx.parse("{\"content\":\"fixed\"}"),
    };
    try ctx.answersValue(reply);
    const out = try ctx.pi(&.{ "-i", "--keybindings", "keys.json", "--theme", "theme.json", "--tools", "write", "--no-session" }, .{
        .input = "bad theme\n/reload\n/hotkeys\n/theme\nbad keys\n/reload\n/hotkeys\n/theme\nupdated\n/reload\n/hotkeys\n/theme\n/quit\n",
    });
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out.stdout, "f8 -> /help"));
    try Case.absent(out.stdout, "f7 -> /help");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.stdout, "f9 -> /help"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out.stdout, "original"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.stdout, "reloaded-custom"));
}

fn configuredTree(ctx: *Case) !void {
    const startup = "{\"treeFilterMode\":\"labeled-only\"}";
    const project = "{\"treeFilterMode\":\"all\"}";
    try ctx.write("agent/settings.json", startup);
    try ctx.write(".pi/settings.json", project);
    try ctx.answers(&.{ "root answer", "first", "other", "final" });
    const output = try run(ctx, "root\rleft\r/label m4 branch-one\r/tree m2\rright\r/tree\r\r" ++ "last\r/quit\r", false);
    try std.testing.expectEqualStrings(try property(ctx, "first", "id"), try property(ctx, "last", "parentId"));
    try std.testing.expectEqualStrings(try property(ctx, "right", "parentId"), try property(ctx, "left", "parentId"));
    try std.testing.expectEqualStrings(startup, try ctx.read("agent/settings.json"));
    try std.testing.expectEqualStrings(project, try ctx.read(".pi/settings.json"));
    try Case.contains(output, "Branch selected.");
}

fn skillCompletion(ctx: *Case) !void {
    const off = "{\"enableSkillCommands\":false}";
    const on = "{\"enableSkillCommands\":true}";
    const full = "beacon-tulip-rare";
    const skill_body = "A harmless named skill body for this fixture.";
    try ctx.write("agent/skills/" ++ full ++ "/SKILL.md", "---\ndescription: A local skill for autocomplete coverage\n---\n" ++ skill_body);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.write("agent/settings.json", off);
    try ctx.answers(&.{"offline visible completion reply"});
    const typed = "/skill:beacon\t\r/quit\r";
    // Assert what Tab actually leaves in the submitted editor. ConPTY may
    // coalesce intermediate frames when Tab and the next key are buffered.
    const hidden = try checkTerm(try terminal.run(ctx, .{ .keys = typed, .session = "hidden.jsonl" }));
    try Case.contains(hidden, "UnknownSkill");
    try Case.absent(hidden, "offline visible completion reply");

    try ctx.write("agent/settings.json", on);
    const visible = try checkTerm(try terminal.run(ctx, .{ .keys = typed, .session = "visible.jsonl" }));
    try Case.absent(visible, "UnknownSkill");
    try Case.contains(visible, "offline visible completion reply");
    try Case.contains(try ctx.read("visible.jsonl"), skill_body);

    try ctx.write("agent/settings.json", off);
    try ctx.answers(&.{"offline explicit skill reply"});
    const explicit = try checkTerm(try terminal.run(ctx, .{ .keys = "/skill:" ++ full ++ "\r/quit\r", .session = "explicit.jsonl" }));
    try Case.contains(explicit, "offline explicit skill reply");
    try Case.contains(try ctx.read("explicit.jsonl"), skill_body);
    const rpc = try ctx.rpc("{\"type\":\"get_commands\"}\n", &.{"--no-session"});
    const commands = try Case.field(try Case.data(rpc[0]), "commands");
    try std.testing.expect(commands == .array);
    try std.testing.expect((try ctx.pick(commands.array.items, "name", "skill:" ++ full)).len == 1);
    try std.testing.expectEqualStrings(off, try ctx.read("agent/settings.json"));
}

fn viewportLimits(ctx: *Case) !void {
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.answers(&.{"not dispatched by typing or cancelling"});
    for ("abcdef") |suffix| {
        const path = try std.fmt.allocPrint(ctx.a, "agent/prompts/picker-{c}.md", .{suffix});
        try ctx.write(path, "Harmless offline prompt template.");
    }
    try ctx.write("agent/settings.json", "{\"autocompleteMaxVisible\":3}");
    const compact = try checkTerm(try terminal.run(ctx, .{ .no_session = true, .stages = &.{
        .{ .keys = "/picker-\t" },
        .{ .wait_for = .{ .saw = "/picker-c" }, .keys = "\x03/quit\r" },
    } }));
    try Case.contains(compact, "/picker-c");
    try Case.absent(compact, "/picker-d");
    try Case.absent(compact, "not dispatched by typing or cancelling");

    try ctx.write("agent/settings.json", "{\"autocompleteMaxVisible\":5}");
    const expanded = try checkTerm(try terminal.run(ctx, .{ .no_session = true, .stages = &.{
        .{ .keys = "/picker-\t" },
        .{ .wait_for = .{ .saw = "/picker-e" }, .keys = "\x03/quit\r" },
    } }));
    try Case.contains(expanded, "/picker-e");
    try Case.absent(expanded, "/picker-f");
    try Case.absent(expanded, "not dispatched by typing or cancelling");
}
