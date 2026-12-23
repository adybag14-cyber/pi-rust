//! Scripted turns, prompt sequence behavior and provider output guards.
const std = @import("std");
const Case = @import("case.zig");
const pixel = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";

pub const cases = .{
    .{ "test_explicit_stateless_collected_print_with_no_input_is_a_noop", emptyExplicitPrint },
    .{ "test_no_session_remains_memory_only", memoryOnly },
    .{ "test_explicit_stateless_print_omits_one_empty_text_attachment", emptyPrintTextAttachment },
    .{ "test_invalid_sessions_never_become_empty_overwrites", invalidSessions },
    .{ "test_export_import_pi_v3_is_offline_and_preserves_source", archive },
    .{ "test_disabled_tools_cannot_mutate_files_and_retain_error_metadata", disabledTools },
    .{ "test_compact_json_delta_times_match_final_usage_without_rebilling", deltaAccounting },
    .{ "test_prompt_sequence_combines_first_input_and_keeps_one_history", firstInput },
    .{ "test_collected_verbose_prompt_sequence_never_prints_partial_answers", verboseCollectedSequence },
    .{ "test_bundled_prompt_sequence_fixture_is_self_contained", bundled },
    .{ "test_prompt_sequence_streams_both_event_formats", sequenceEvents },
    .{ "test_prompt_sequence_preflights_all_inputs_offline_without_tool_grants", preflight },
    .{ "test_prompt_sequence_aborts_after_failure_and_retains_completed_turns", interrupted },
    .{ "test_prompt_sequence_retries_share_a_single_turn_budget", retryBudget },
    .{ "test_prompt_sequence_collected_turn_limit_keeps_history_without_partial_stdout", sequenceCollectedTurnLimit },
    .{ "test_read_demo_runs_real_tool_and_verifies_history_with_offline_chunks", readDemo },
    .{ "test_offline_expectations_cover_the_transport_and_private_envelope", expectationGuards },
    .{ "test_report_output_cutoff_cli_preserves_admission_before_requests", outputCutoffCliPreflight },
    .{ "test_rpc_rejected_input_rolls_back_active_leaf_without_resending", rollback },
};

fn rows(ctx: *Case, file: []const u8) ![]const Case.Json {
    return ctx.jsonLines(try ctx.read(file));
}

fn singleSession(ctx: *Case) ![]const u8 {
    const files = try ctx.sessionFiles();
    try std.testing.expectEqual(@as(usize, 1), files.len);
    return files[0];
}

fn trim(output: []const u8) []const u8 {
    return std.mem.trim(u8, output, " \t\r\n");
}

fn findText(ctx: *Case, records: []const Case.Json, key: []const u8) ![]const []const u8 {
    const out = try ctx.a.alloc([]const u8, records.len);
    for (out, records) |*value, record| value.* = try Case.text(record, key);
    return out;
}

fn emptyExplicitPrint(ctx: *Case) !void {
    try ctx.answers(&.{});
    for ([_][]const u8{ "--print", "-p" }) |flag| {
        const out = try ctx.pi(&.{ flag, "--no-session", "--no-tools" }, .{});
        try std.testing.expectEqualStrings("", out.stdout);
        try std.testing.expectEqualStrings("", out.stderr);
    }

    const refusals = [_]struct { argv: []const []const u8, input: []const u8 = "" }{
        .{ .argv = &.{ "--print", "--no-session", "--no-tools", "" } },
        .{ .argv = &.{ "--print", "--no-session", "--no-tools", " \t" } },
        .{ .argv = &.{ "--print", "--no-session", "--no-tools" }, .input = " \t\n" },
        .{ .argv = &.{ "--no-session", "--no-tools" } },
        .{ .argv = &.{ "--print", "--no-session", "--no-tools", "--verbose" } },
        .{ .argv = &.{ "--print", "--no-session", "--no-tools", "--mode", "json" } },
    };
    for (refusals) |item| {
        const out = try ctx.pi(item.argv, .{ .input = item.input, .success = false });
        try std.testing.expectEqualStrings("", out.stdout);
        try Case.contains(out.stderr, "pi: ExpectedPrompt");
    }

    try ctx.answers(&.{"Fictional final answer"});
    const ordinary = try ctx.pi(&.{ "--print", "--no-session", "--no-tools", "Fictional question" }, .{});
    try std.testing.expectEqualStrings("Fictional final answer\n", ordinary.stdout);
    try std.testing.expectEqualStrings("", ordinary.stderr);
    try std.testing.expect(!(try ctx.exists("sessions")));
}

fn memoryOnly(ctx: *Case) !void {
    _ = try ctx.pi(&.{ "--interactive", "--no-session" }, .{ .input = "first\n/clone\n/fork\nsecond\n/new\nthird\n/quit\n" });
    var walk = try ctx.dir.walk(ctx.a);
    defer walk.deinit();
    while (try walk.next(ctx.io)) |entry| try std.testing.expect(!std.mem.endsWith(u8, entry.basename, ".jsonl"));
}

fn emptyPrintTextAttachment(ctx: *Case) !void {
    const name = "empty-print-attachment.txt";
    const base = [_][]const u8{ "--print", "--no-session", "--no-tools", "@" ++ name };
    const with_question = base ++ [_][]const u8{"Fictional literal question"};
    try ctx.write(name, "");
    try ctx.answers(&.{});
    const empty = try ctx.pi(&base, .{});
    try std.testing.expectEqualStrings("", empty.stdout);
    try std.testing.expectEqualStrings("", empty.stderr);

    try ctx.answersValue(.{.{
        .content = "One fictional answer.",
        .expect = .{ .last_contains = "Fictional literal question", .message_count = @as(usize, 2), .tools = [0][]const u8{} },
    }});
    const ordinary = try ctx.pi(&with_question, .{});
    try std.testing.expectEqualStrings("One fictional answer.\n", ordinary.stdout);
    try std.testing.expectEqualStrings("", ordinary.stderr);

    // The fictional mock can distinguish the exact old attachment label
    // from an unchanged literal question. Explicit blanks keep that old path.
    try ctx.answersValue(.{.{
        .content = "Legacy attachment label.",
        .expect = .{ .last_contains = "File " ++ name ++ ":" },
    }});
    const omitted = try ctx.pi(&with_question, .{ .success = false });
    try std.testing.expectEqualStrings("", omitted.stdout);
    try Case.contains(omitted.stderr, "MockMessageMismatch");
    const explicit_blank = try ctx.pi(&(base ++ [_][]const u8{""}), .{});
    try std.testing.expectEqualStrings("Legacy attachment label.\n", explicit_blank.stdout);
    try std.testing.expectEqualStrings("", try ctx.read(name));

    try ctx.write(name, "Fictional nonempty attachment.");
    try ctx.answersValue(.{.{
        .content = "Ordinary attachment kept.",
        .expect = .{ .last_contains = "File " ++ name ++ ":\nFictional nonempty attachment." },
    }});
    const nonempty = try ctx.pi(&with_question, .{});
    try std.testing.expectEqualStrings("Ordinary attachment kept.\n", nonempty.stdout);
    try std.testing.expectEqualStrings("Fictional nonempty attachment.", try ctx.read(name));
    try std.testing.expect(!(try ctx.exists("sessions")));
}

fn invalidSessions(ctx: *Case) !void {
    for ([_][]const u8{ "not JSON", "{\"type\":\"header\",\"id\":\"s\",\"cwd\":\"here\"}\n{\"truncated\":" }) |raw| {
        try ctx.write("important.jsonl", raw);
        _ = try ctx.pi(&.{ "--session", try ctx.path("important.jsonl"), "-p", "first" }, .{ .success = false });
        try std.testing.expectEqualStrings(raw, try ctx.read("important.jsonl"));
    }
}

fn archive(ctx: *Case) !void {
    const source =
        \\{"type":"session","id":"v3","version":3,"cwd":"."}
        \\{"type":"message","id":"1","parentId":null,"message":{"role":"user","content":"obsolete"}}
        \\{"type":"message","id":"2","parentId":"1","message":{"role":"assistant","content":[{"type":"thinking","thinking":"private text"},{"type":"text","text":"reply <&>"}]}}
        \\{"type":"context_edit","id":"3","parentId":"2","targetId":"1","replacement":null}
    ;
    try ctx.write("archive.jsonl", source);
    _ = try ctx.pi(&.{ "--offline", "--export", "archive.jsonl" }, .{ .mock = false });
    const html = try ctx.read("pi-session-archive.html");
    try Case.contains(html, "reply &lt;&amp;&gt;");
    try Case.absent(html, "private text");
    try Case.absent(html, "obsolete");
    _ = try ctx.pi(&.{ "--export", "archive.jsonl", "out.html" }, .{ .mock = false });
    _ = try ctx.pi(&.{ "--session", "archive.jsonl", "--export", "other.html" }, .{ .mock = false });
    try std.testing.expectEqualStrings(try ctx.read("out.html"), try ctx.read("other.html"));
    _ = try ctx.pi(&.{ "--export", "archive.jsonl", "archive.jsonl" }, .{ .mock = false, .success = false });
    _ = try ctx.pi(&.{ "--session", "archive.jsonl", "-p", "carry on" }, .{});
    try std.testing.expectEqualStrings(source, try ctx.read("archive.jsonl"));
    const native = try rows(ctx, try singleSession(ctx));
    try std.testing.expectEqualStrings("reply <&>", try Case.text(native[1], "content"));
    try std.testing.expectEqualStrings("carry on", try Case.text(native[2], "content"));
}

fn disabledTools(ctx: *Case) !void {
    try ctx.write("answers.json",
        \\[{"content":"requesting write","usage":{"input":10,"output":5,"cacheRead":2},
        \\"tool_calls":[{"name":"write","id":"w1","arguments":"{\"path\":\"blocked.txt\",\"content\":\"no\"}"}]},
        \\{"content":"denied"}]
    );
    for ([_][]const []const u8{ &.{"--no-tools"}, &.{ "--tools", "read" }, &.{ "--exclude-tools", "write" } }) |guard| {
        const args = try std.mem.concat(ctx.a, []const u8, &.{ &.{ "--mode", "json", "--session", "guard.jsonl" }, guard, &.{"test"} });
        const out = try ctx.pi(args, .{});
        try std.testing.expect(!(try ctx.exists("blocked.txt")));
        const events = try ctx.jsonLines(out.stdout);
        try Case.expectStringList(&.{ "user", "assistant", "tool_call", "tool_result", "assistant", "done" }, try findText(ctx, events, "type"));
        try std.testing.expect(try Case.truth(events[3], "isError"));
        const stored = try rows(ctx, "guard.jsonl");
        const stored_message = stored[stored.len - 3];
        try std.testing.expectEqual(@as(i64, 17), try Case.number(try Case.field(stored_message, "usage"), "totalTokens"));
        try std.testing.expectEqual(@as(i64, 17), try Case.number(try Case.field(events[1], "usage"), "totalTokens"));
        for ([_][]const u8{ "timestamp", "durationMs" }) |key|
            try std.testing.expect(Case.jsonEqual(try Case.field(stored_message, key), try Case.field(events[1], key)));
        try std.testing.expectEqualStrings("mock", try Case.text(events[1], "provider"));
        const entry = try Case.text(events[1], "entryId");
        try std.testing.expectEqualStrings(try Case.text(stored_message, "id"), entry);
        try std.testing.expectEqualStrings(entry, try Case.text(events[3], "parentId"));
        try std.testing.expectEqualStrings("w1", try Case.text(events[3], "id"));
        try std.testing.expect(!events[4].object.contains("usage"));
        try std.testing.expect(!events[5].object.contains("usage"));
        try std.testing.expect((try Case.number(stored_message, "timestamp")) > 0);
        try std.testing.expect(try Case.truth(stored[stored.len - 2], "isError"));
        try std.testing.expectEqualStrings("write", try Case.text(stored[stored.len - 2], "toolName"));
    }
}

fn nonnegative(value: Case.Json) bool {
    return switch (value) {
        .integer => value.integer >= 0,
        .float => value.float >= 0,
        else => false,
    };
}

fn deltaAccounting(ctx: *Case) !void {
    try ctx.write("answers.json", "[{\"chunks\":[\"one\",\" two\"],\"usage\":{\"input\":10,\"output\":2}}]");
    const result = try ctx.pi(&.{ "--no-session", "--no-tools", "--mode", "json", "--stream", "hello" }, .{});
    const events = try ctx.jsonLines(result.stdout);
    try std.testing.expectEqual(@as(usize, 5), events.len);
    const user, const first, const second, const response, const done = .{ events[0], events[1], events[2], events[3], events[4] };
    try std.testing.expect(!user.object.contains("parentId"));
    try std.testing.expectEqualStrings(try Case.text(user, "entryId"), try Case.text(response, "parentId"));
    try std.testing.expectEqual(@as(i64, 12), try Case.number(try Case.field(response, "usage"), "totalTokens"));
    try std.testing.expect(nonnegative(try Case.field(response, "durationMs")));
    for ([_]Case.Json{ first, second }) |row|
        try std.testing.expect(Case.jsonEqual(try Case.field(response, "timestamp"), try Case.field(row, "timestamp")));
    const joined = try std.mem.concat(ctx.a, u8, &.{ try Case.text(first, "text"), try Case.text(second, "text") });
    try std.testing.expectEqualStrings(joined, try Case.text(response, "text"));
    for ([_]Case.Json{ user, first, second, done }) |row| {
        try std.testing.expect(!row.object.contains("usage"));
        try std.testing.expect(!row.object.contains("durationMs"));
    }
}

fn firstInput(ctx: *Case) !void {
    try ctx.write("a.txt", "context");
    const decoder = std.base64.standard.Decoder;
    const png = try ctx.a.alloc(u8, try decoder.calcSizeForSlice(pixel));
    try decoder.decode(png, pixel);
    try ctx.write("a.png", png);
    try ctx.write("answers.json",
        \\[{"content":"earlier","expect":{"last_contains":"pipe\nFile a.txt:\ncontext\nfirst","tools":[],"last_images":1}},
        \\{"content":"later","expect":{"last_contains":"follow up","tools":[],"last_images":0,
        \\"roles":["system","user","assistant","user"]}}]
    );
    const out = try ctx.pi(&.{ "--prompt-sequence", "@a.txt", "@a.png", "first", "follow up" }, .{ .input = "pipe" });
    try std.testing.expectEqualStrings("later", trim(out.stdout));
    const path = try singleSession(ctx);
    try Case.absent(try ctx.read(path), pixel);
    try ctx.write("answers.json", "[{\"content\":\"done\",\"expect\":{\"message_count\":6}}]");
    try std.testing.expectEqualStrings("done", trim((try ctx.pi(&.{ "--session", path, "--no-tools", "-p", "check" }, .{})).stdout));
    try ctx.write("answers.json", "[{\"content\":\"joined\",\"expect\":{\"last_contains\":\"first follow up\"}}]");
    try std.testing.expectEqualStrings("joined", trim((try ctx.pi(&.{ "--no-session", "-p", "first", "follow up" }, .{})).stdout));
}

fn verboseCollectedSequence(ctx: *Case) !void {
    const options = [_][]const u8{ "--prompt-sequence", "--verbose", "--retries", "0" };
    try ctx.write("answers.json",
        \\[{"content":"Fictional first reply.","expect":{"last_contains":"first fictional input","roles":["system","user"],"tools":[],"streaming":false}},
        \\{"content":"Fictional final reply.","expect":{"last_contains":"second fictional input","roles":["system","user","assistant","user"],"tools":[],"streaming":false}}]
    );
    const successful = try ctx.pi(&(options ++ [_][]const u8{ "--no-session", "first fictional input", "second fictional input" }), .{});
    try std.testing.expectEqualStrings("Fictional final reply.\n", successful.stdout);
    try std.testing.expectEqualStrings("", successful.stderr);
    try std.testing.expect(!(try ctx.exists("sessions")));

    try ctx.write("answers.json",
        \\[{"content":"Fictional durable reply.","expect":{"last_contains":"first fictional input","roles":["system","user"],"tools":[],"streaming":false}},
        \\{"failure":"interrupted","expect":{"last_contains":"second fictional input","roles":["system","user","assistant","user"],"tools":[],"streaming":false}},
        \\{"content":"Fictional forbidden third reply."}]
    );
    const interrupted_run = try ctx.pi(&(options ++ [_][]const u8{ "first fictional input", "second fictional input", "third fictional input" }), .{ .success = false });
    try Case.contains(interrupted_run.stderr, "pi: IncompleteStream");
    try std.testing.expectEqualStrings("", interrupted_run.stdout);

    const records = try rows(ctx, try singleSession(ctx));
    try std.testing.expectEqual(@as(usize, 3), records.len);
    try std.testing.expectEqualStrings("header", try Case.text(records[0], "type"));
    try std.testing.expectEqualStrings("user", try Case.text(records[1], "role"));
    try std.testing.expectEqualStrings("first fictional input", try Case.text(records[1], "content"));
    try std.testing.expect((try Case.field(records[1], "parentId")) == .null);
    try std.testing.expectEqualStrings("assistant", try Case.text(records[2], "role"));
    try std.testing.expectEqualStrings("Fictional durable reply.", try Case.text(records[2], "content"));
    try std.testing.expectEqualStrings(try Case.text(records[1], "id"), try Case.text(records[2], "parentId"));
    try std.testing.expectEqualStrings(try Case.text(records[2], "id"), try Case.text(records[0], "tipId"));
}

fn bundled(ctx: *Case) !void {
    try ctx.write("offline-sequence.json", @embedFile("sequence-demo"));
    const out = try ctx.pi(&.{ "--mock-script", "offline-sequence.json", "--no-session", "--prompt-sequence", "Remember cobalt", "Which colour?" }, .{ .mock = false });
    try std.testing.expectEqualStrings("Cobalt.", trim(out.stdout));
}

fn sequenceEvents(ctx: *Case) !void {
    try ctx.write("answers.json", "[{\"chunks\":[\"a\",\"b\"]},{\"chunks\":[\"c\",\"d\"]}]");
    const args = [_][]const u8{ "--no-session", "--prompt-sequence", "--mode", "json", "--stream", "one", "two" };
    const compact = try ctx.jsonLines((try ctx.pi(&args, .{})).stdout);
    try std.testing.expectEqual(@as(usize, 10), compact.len);
    try std.testing.expectEqualStrings(try Case.text(compact[3], "entryId"), try Case.text(compact[5], "parentId"));
    for ([_]usize{ 0, 3, 5, 8 }, [_][]const u8{ "one", "ab", "two", "cd" }) |i, text|
        try std.testing.expectEqualStrings(text, try Case.text(compact[i], "text"));
    const events = try ctx.jsonLines((try ctx.pi(&(args ++ [_][]const u8{ "--event-format", "pi" }), .{})).stdout);
    try std.testing.expectEqualStrings("session", try Case.text(events[0], "type"));
    try std.testing.expectEqual(@as(usize, 1), (try ctx.pick(events, "type", "session")).len);
    var seen_agent: std.ArrayList([]const u8) = .empty;
    for (try findText(ctx, events, "type")) |name| {
        if (std.mem.startsWith(u8, name, "agent_")) try seen_agent.append(ctx.a, name);
    }
    try Case.expectStringList(&.{ "agent_start", "agent_end", "agent_start", "agent_end" }, seen_agent.items);
    const ended = try ctx.pick(events, "type", "agent_end");
    try std.testing.expectEqual(@as(usize, 2), ended.len);
    for (ended, [_][]const u8{ "ab", "cd" }) |message, expected| {
        const contents = (try Case.field(message, "messages")).array.items;
        const first = try Case.at(try Case.field(contents[contents.len - 1], "content"), 0);
        try std.testing.expectEqualStrings(expected, try Case.text(first, "text"));
    }
}

fn preflight(ctx: *Case) !void {
    const many = [_][]const u8{"one"} ** 65;
    const Variant = struct { extra: []const []const u8, message: []const u8 };
    for ([_]Variant{
        .{ .extra = &.{ "one", "/login test" }, .message = "LoginCommandInPrompt" },
        .{ .extra = &.{ "one", "  " }, .message = "ExpectedPrompt" },
        .{ .extra = &.{ "--tools", "write", "one" }, .message = "SequenceDisallowsTools" },
        .{ .extra = &.{ "--mode", "rpc", "one" }, .message = "ConflictingModes" },
        .{ .extra = &.{ "--max-turns", "1", "one", "two" }, .message = "TurnLimit" },
        .{ .extra = &many, .message = "TooManyPrompts" },
    }) |example| {
        const args = try std.mem.concat(ctx.a, []const u8, &.{ &.{"--prompt-sequence"}, example.extra });
        const out = try ctx.pi(args, .{ .success = false });
        try Case.contains(out.stderr, example.message);
        try std.testing.expectEqualStrings("", out.stdout);
    }
    try ctx.env.put("PI_MOCK_SCRIPT", try ctx.path("answers.json"));
    const missing = try ctx.pi(&.{ "--prompt-sequence", "one" }, .{ .mock = false, .success = false });
    try Case.contains(missing.stderr, "ExpectedMockScript");
    try std.testing.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn interrupted(ctx: *Case) !void {
    try ctx.write("answers.json", "[{\"content\":\"kept\"},{\"failure\":\"interrupted\"},{\"content\":\"must not run\"}]");
    const out = try ctx.pi(&.{ "--prompt-sequence", "--mode", "json", "--event-format", "pi", "first", "second", "third" }, .{ .success = false });
    try Case.absent(out.stdout, "must not run");
    try std.testing.expectEqual(@as(usize, 2), (try ctx.pick(try ctx.jsonLines(out.stdout), "type", "agent_start")).len);
    const path = try singleSession(ctx);
    try ctx.write("answers.json", "[{\"content\":\"ok\",\"expect\":{\"message_count\":4}}]");
    _ = try ctx.pi(&.{ "--session", path, "--no-tools", "-p", "fourth" }, .{});
}

fn retryBudget(ctx: *Case) !void {
    try ctx.write("answers.json", "[{\"failure\":\"rate_limit\"},{\"content\":\"success on retry\"},{\"content\":\"must not run\"}]");
    const base = [_][]const u8{ "--prompt-sequence", "--no-session", "--max-turns", "2", "--retries", "1", "--retry-delay-ms", "10" };
    for ([_][]const []const u8{ &.{}, &.{ "--mode", "json" }, &.{ "--mode", "json", "--event-format", "pi" } }) |mode| {
        const out = try ctx.pi(try std.mem.concat(ctx.a, []const u8, &.{ &base, mode, &.{ "first", "second" } }), .{ .success = false });
        try Case.contains(out.stderr, "TurnLimit");
        try Case.absent(out.stdout, "must not run");
        if (mode.len > 0) try Case.contains(out.stdout, "success on retry");
    }
}

fn sequenceCollectedTurnLimit(ctx: *Case) !void {
    try ctx.write("answers.json",
        \\[{"failure":"rate_limit"},
        \\{"content":"fictional earlier reply","expect":{"last_contains":"first owned prompt","tools":[]}},
        \\{"content":"fictional unexpected reply","expect":{"last_contains":"later owned prompt","tools":[]}}]
    );
    const out = try ctx.pi(&.{
        "--prompt-sequence",
        "--max-turns",
        "2",
        "--retries",
        "1",
        "--retry-delay-ms",
        "10",
        "first owned prompt",
        "later owned prompt",
    }, .{ .success = false });
    try Case.contains(out.stderr, "TurnLimit");
    try std.testing.expectEqualStrings("", out.stdout);

    const records = try rows(ctx, try singleSession(ctx));
    try std.testing.expectEqual(@as(usize, 3), records.len);
    try std.testing.expectEqualStrings("header", try Case.text(records[0], "type"));
    try std.testing.expectEqualStrings("user", try Case.text(records[1], "role"));
    try std.testing.expectEqualStrings("first owned prompt", try Case.text(records[1], "content"));
    try std.testing.expect((try Case.field(records[1], "parentId")) == .null);
    try std.testing.expectEqualStrings("assistant", try Case.text(records[2], "role"));
    try std.testing.expectEqualStrings("fictional earlier reply", try Case.text(records[2], "content"));
    try std.testing.expectEqualStrings(try Case.text(records[1], "id"), try Case.text(records[2], "parentId"));
    try std.testing.expectEqualStrings(try Case.text(records[2], "id"), try Case.text(records[0], "tipId"));
}

fn readDemo(ctx: *Case) !void {
    try ctx.write("offline-read.json", @embedFile("read-demo"));
    try ctx.write("README.md", "# pi-zig\nSecond line");
    const base = [_][]const u8{ "--offline", "--mock-script", "offline-read.json", "--tools", "read", "--no-session" };
    const out = try ctx.pi(&(base ++ [_][]const u8{ "-p", "title?" }), .{ .mock = false });
    try std.testing.expectEqualStrings("Verified the title: pi-zig.", trim(out.stdout));
    const streamed = try ctx.pi(&(base ++ [_][]const u8{ "--stream", "--mode", "json", "title?" }), .{ .mock = false });
    const events = try ctx.pick(try ctx.jsonLines(streamed.stdout), "type", "text_delta");
    try Case.expectStringList(&.{ "Checking ", "README.md", "Verified the title: ", "pi-zig." }, try findText(ctx, events, "text"));
    try ctx.write("README.md", "unrelated-source-do-not-log");
    const mismatch = try ctx.pi(&(base ++ [_][]const u8{ "-p", "title?" }), .{ .mock = false, .success = false });
    try Case.contains(mismatch.stderr, "MockMessageMismatch");
    try Case.absent(mismatch.stderr, "unrelated-source-do-not-log");
    try Case.absent(mismatch.stdout, "unrelated-source-do-not-log");
    const denied = try ctx.pi(&(base ++ [_][]const u8{ "--no-tools", "-p", "title?" }), .{ .mock = false, .success = false });
    try Case.contains(denied.stderr, "MockToolSetMismatch");
}

fn expectationGuards(ctx: *Case) !void {
    const Expect = struct { streaming: bool = true, message_count: usize = 2, system_contains: []const u8 = "private-policy", roles: [2][]const u8 = .{ "system", "user" }, tools: [0][]const u8 = .{}, continuations: usize = 0 };
    const args = [_][]const u8{ "--system-prompt", "private-policy-1234", "--no-session", "--stream", "--no-tools", "-p", "hello" };
    try ctx.answersValue(.{.{ .chunks = .{ "one", "two" }, .expect = Expect{} }});
    try Case.contains((try ctx.pi(&args, .{})).stdout, "onetwo");
    const Check = struct { expect: Expect, error_name: []const u8 };
    for ([_]Check{
        .{ .expect = .{ .streaming = false }, .error_name = "MockStreamMismatch" },
        .{ .expect = .{ .message_count = 3 }, .error_name = "MockMessageCountMismatch" },
        .{ .expect = .{ .system_contains = "unseen" }, .error_name = "MockSystemMismatch" },
        .{ .expect = .{ .continuations = 1 }, .error_name = "MockContinuationCountMismatch" },
    }) |check| {
        try ctx.answersValue(.{.{ .chunks = .{"forbidden-output"}, .expect = check.expect }});
        const mismatch = try ctx.pi(&args, .{ .success = false });
        try Case.contains(mismatch.stderr, check.error_name);
        for ([_][]const u8{ "private-policy", "forbidden-output" }) |secret| {
            try Case.absent(mismatch.stdout, secret);
            try Case.absent(mismatch.stderr, secret);
        }
    }
}

fn outputCutoffCliPreflight(ctx: *Case) !void {
    const absent_key = "PI_FIXTURE_PROVIDER_KEY";
    try std.testing.expect(ctx.env.get(absent_key) == null);
    // The isolated child has no value for this fixture variable. Passing
    // cutoff admission reaches MissingKeyVariable before any client or Store.
    const common = [_][]const u8{ "-p", "--no-session", "--api-key-env", absent_key };
    const chat = [_][]const u8{ "--provider", "openai", "--api", "openai-completions" };
    const implicit_openai = [_][]const u8{ "--provider", "openai" };
    const responses = [_][]const u8{ "--provider", "openai", "--api", "openai-responses" };
    const messages = [_][]const u8{ "--provider", "anthropic" };
    const google = [_][]const u8{ "--provider", "google" };
    const no_tools = [_][]const u8{"--no-tools"};
    const cap = [_][]const u8{ "--max-output-tokens", "17" };
    const collected = no_tools ++ cap;
    const compact = [_][]const u8{
        "--no-builtin-tools",
        "--mode",
        "json",
        "--event-format",
        "pi",
        "--stream",
        "--pi-wire-deltas",
    };
    const forced_profile = "{\"transport\":\"sse\"}";
    const Variant = struct {
        extra: []const []const u8,
        error_name: []const u8,
        report: bool = true,
        force_responses_sse: bool = false,
    };
    for ([_]Variant{
        .{ .extra = &(collected ++ chat), .error_name = "MissingKeyVariable" },
        .{ .extra = &(collected ++ responses), .error_name = "MissingKeyVariable" },
        .{ .extra = &(collected ++ messages), .error_name = "MissingKeyVariable" },
        .{ .extra = &(collected ++ google), .error_name = "MissingKeyVariable" },
        .{ .extra = &(compact ++ cap ++ chat), .error_name = "MissingKeyVariable" },
        .{ .extra = &(compact ++ cap ++ responses), .error_name = "ExpectedChatOutputCutoff" },
        .{ .extra = &(cap ++ responses), .error_name = "ExpectedChatOutputCutoff" },
        .{ .extra = &(collected ++ responses ++ [_][]const u8{ "--tools", "read" }), .error_name = "ExpectedChatOutputCutoff" },
        .{ .extra = &(collected ++ implicit_openai), .error_name = "ExpectedChatOutputCutoff" },
        .{ .extra = &(collected ++ implicit_openai), .error_name = "MissingKeyVariable", .report = false },
        .{ .extra = &(collected ++ [_][]const u8{ "--provider", "xai", "--api", "openai-responses" }), .error_name = "ExpectedChatOutputCutoff" },
        .{ .extra = &(no_tools ++ responses), .error_name = "ExpectedChatOutputCutoff" },
        .{ .extra = &(no_tools ++ messages), .error_name = "ExpectedChatOutputCutoff" },
        .{ .extra = &(no_tools ++ google), .error_name = "ExpectedChatOutputCutoff" },
        .{ .extra = &(collected ++ google ++ [_][]const u8{ "--api", "openai-responses" }), .error_name = "ProviderMismatch" },
        .{ .extra = &(collected ++ messages ++ [_][]const u8{"--stream"}), .error_name = "ExpectedChatOutputCutoff" },
        .{ .extra = &(collected ++ responses ++ [_][]const u8{"--offline"}), .error_name = "ExpectedMockScript" },
        .{ .extra = &(collected ++ responses), .error_name = "ExpectedChatOutputCutoff", .force_responses_sse = true },
    }) |variant| {
        if (variant.force_responses_sse) try ctx.write("agent/settings.json", forced_profile);
        const opt_in: []const []const u8 = if (variant.report) &.{"--report-output-cutoff"} else &.{};
        const argv = try std.mem.concat(ctx.a, []const u8, &.{ &common, opt_in, variant.extra, &.{"fictional cutoff launch"} });
        const result = try ctx.pi(argv, .{ .mock = false, .success = false });
        try std.testing.expect(result.term == .exited and result.term.exited == 1);
        try std.testing.expectEqualStrings("", result.stdout);
        const expected = try std.fmt.allocPrint(ctx.a, "pi: {s}", .{variant.error_name});
        try std.testing.expectEqualStrings(expected, trim(result.stderr));
    }
    try std.testing.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
    try std.testing.expectEqualStrings(forced_profile, try ctx.read("agent/settings.json"));
}

fn rollback(ctx: *Case) !void {
    try ctx.write("answers.json",
        \\[{"content":"previous"},{"chunks":["unfinished"],"failure":"interrupted"},
        \\{"expect":{"roles":["user","assistant","user"],"last_contains":"fresh"},"content":"recovered"}]
    );
    const events = try ctx.rpc(
        \\{"type":"prompt","message":"ok"}
        \\{"type":"prompt","message":"not-for-replay"}
        \\{"type":"get_messages","id":"after"}
        \\{"type":"prompt","message":"fresh"}
        \\{"type":"get_messages","id":"last"}
        \\
    , &.{"--stream"});
    const replies = try ctx.pick(events, "type", "response");
    for ([_][]const u8{ "after", "last" }, [_]usize{ 2, 4 }) |id, n| {
        const one = try ctx.pick(replies, "id", id);
        try std.testing.expectEqual(@as(usize, 1), one.len);
        try std.testing.expectEqual(n, try Case.count(try Case.data(one[0]), "messages"));
    }
    for ([_][]const u8{ "turn", "message" }) |kind| {
        const start = try std.fmt.allocPrint(ctx.a, "{s}_start", .{kind});
        const end = try std.fmt.allocPrint(ctx.a, "{s}_end", .{kind});
        try std.testing.expectEqual((try ctx.pick(events, "type", start)).len, (try ctx.pick(events, "type", end)).len);
    }
    var failed: usize = 0;
    for (try ctx.pick(events, "type", "turn_end")) |row| {
        const msg = try Case.field(row, "message");
        if (Case.eql(try Case.text(msg, "stopReason"), "error")) {
            failed += 1;
            try std.testing.expectEqual(@as(usize, 0), try Case.count(msg, "content"));
            try Case.absent(try std.json.Stringify.valueAlloc(ctx.a, msg, .{}), "unfinished");
        }
    }
    try std.testing.expectEqual(@as(usize, 1), failed);
    const log = try ctx.read(try singleSession(ctx));
    try Case.absent(log, "not-for-replay");
    try Case.absent(log, "unfinished");
    try Case.contains(log, "recovered");
}
