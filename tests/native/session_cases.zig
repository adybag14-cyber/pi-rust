//! Session archive and transcript checks through the installed executable.
const std = @import("std");
const Case = @import("case.zig");
const Endpoint = @import("loopback.zig");

pub const cases = .{
    .{ "test_archives_preserve_truncation_and_refuse_pending_or_deferred_replay", archiveStatus },
    .{ "test_replay_partial_tool_branch_is_inert_and_completes_only_missing_links", partial },
    .{ "test_replay_unmatched_result_stops_before_a_provider_request", unmatched },
    .{ "test_labelled_tree_navigation_keeps_metadata_out_of_provider_context", branchesAndLabels },
    .{ "test_reserved_tree_reviews_are_read_only_and_never_send_redirected_commands", treeReviewWithoutTerminal },
    .{ "test_label_clear_and_invalid_values_leave_tree_and_leaf_intact", labelClear },
    .{ "test_posix_fullscreen_copy_projects_only_safe_authored_assistant_text", fullscreenAuthoredClipboard },
    .{ "test_pi_branch_listing_and_selection_keep_siblings_out_of_context", selectPiBranch },
    .{ "test_fullscreen_fork_seeds_only_safe_owned_authored_draft_bytes", foregroundForkAuthoredDraft },
    .{ "test_fullscreen_fork_picker_chronology_preserves_latest_match_and_exact_drafts", forkChronologyDrafts },
    .{ "test_posix_owned_fork_bare_escape_cancels_filtered_row_without_mutation", forkBareEscapeFilteredCancel },
    .{ "test_posix_owned_fork_omitted_escape_timeout_cancels_without_mutation", forkDefaultEscapeFilteredCancel },
    .{ "test_windows_owned_fork_bare_escape_cancels_filtered_row_without_mutation", forkWindowsExplicitEscapeCancel },
    .{ "test_windows_owned_fork_omitted_escape_timeout_cancels_without_mutation", forkWindowsDefaultEscapeCancel },
    .{ "test_branch_topology_matches_independent_walk_of_large_forest", forest },
    .{ "test_rpc_context_counts_match_active_messages_after_branch_selection", contextCounts },
    .{ "test_cli_bare_session_refuses_unrelated_basename_before_resume", bareSessionBasenameIdentity },
    .{ "test_exact_session_ids_create_resume_and_fork_without_prefix_or_case_confusion", exactIds },
    .{ "test_cli_bare_fork_refuses_unrelated_basename_before_copying", bareForkBasenameIdentity },
};

fn rows(ctx: *Case, path: []const u8) ![]const Case.Json {
    return ctx.jsonLines(try ctx.read(path));
}

fn lastRow(ctx: *Case, path: []const u8) !Case.Json {
    const records = try rows(ctx, path);
    return if (records.len == 0) error.NoArchiveRows else records[records.len - 1];
}

fn putArchive(ctx: *Case, status: []const u8) !void {
    const content = try std.mem.concat(ctx.a, u8, &.{
        \\{"type":"session","version":3,"id":"example","cwd":"."}
        \\{"type":"message","id":"q","parentId":null,"message":{"role":"user","content":"hello"}}
        \\{"type":"message","id":"a","parentId":"q","message":{"role":"assistant","stopReason":"
        ,
        status,
        \\","content":"partial output"}}
        ,
    });
    try ctx.write("incoming.jsonl", content);
}

fn archiveStatus(ctx: *Case) !void {
    try putArchive(ctx, "length");
    _ = try ctx.pi(&.{ "--convert-tree", "incoming.jsonl", "native.jsonl" }, .{ .mock = false });
    try std.testing.expectEqualStrings("length", try Case.text(try lastRow(ctx, "native.jsonl"), "stopReason"));
    _ = try ctx.pi(&.{ "--export-jsonl", "native.jsonl", "result.jsonl" }, .{ .mock = false });
    try std.testing.expectEqualStrings("length", try Case.text(try Case.field(try lastRow(ctx, "result.jsonl"), "message"), "stopReason"));
    _ = try ctx.pi(&.{ "--export", "native.jsonl", "view.html" }, .{ .mock = false });
    try Case.contains(try ctx.read("view.html"), "(output truncated)");
    for ([_][]const u8{ "pending", "deferred", "unknown" }) |status| {
        try putArchive(ctx, status);
        const before = try ctx.read("incoming.jsonl");
        const failed = try ctx.pi(&.{ "--export-jsonl", "incoming.jsonl", "not-emitted.jsonl" }, .{ .mock = false, .success = false });
        try Case.contains(failed.stderr, if (Case.eql(status, "unknown")) "UnsupportedStopReason" else "IncompleteProviderSession");
        try std.testing.expect(!(try ctx.exists("not-emitted.jsonl")));
        try std.testing.expectEqualStrings(before, try ctx.read("incoming.jsonl"));
    }
    _ = try ctx.pi(&.{ "--session-leaf", "q", "--export-jsonl", "incoming.jsonl", "earlier.jsonl" }, .{ .mock = false });
    try std.testing.expectEqualStrings("q", try Case.text(try lastRow(ctx, "earlier.jsonl"), "id"));
}

const ok_reply: Endpoint.Reply = .{ .body = "{\"choices\":[{\"message\":{\"content\":\"ok\"}}]}" };

fn partial(ctx: *Case) !void {
    try ctx.write("pi-v3.jsonl",
        \\{"type":"session","version":3,"id":"example","cwd":"/example"}
        \\{"type":"message","id":"q","parentId":null,"message":{"role":"user","content":"original"}}
        \\{"type":"message","id":"a","parentId":"q","message":{"role":"assistant","content":[{"type":"toolCall","id":"one","name":"read","arguments":{"path":"a"}},{"type":"toolCall","id":"two","name":"write","arguments":{"path":"never.txt","content":"no"}}]}}
        \\{"type":"message","id":"partial","parentId":"a","message":{"role":"toolResult","toolCallId":"one","toolName":"read","content":"existing"}}
        \\{"type":"message","id":"failed","parentId":"partial","message":{"role":"assistant","stopReason":"aborted","content":"never forward"}}
        \\{"type":"message","id":"sibling","parentId":"partial","message":{"role":"toolResult","toolCallId":"two","toolName":"write","content":"other branch"}}
    );
    const before = try ctx.read("pi-v3.jsonl");
    var server: Endpoint = undefined;
    const url = try server.create(ctx, &.{ok_reply});
    defer server.destroy();
    _ = try ctx.pi(&.{
        "--provider",     "openai", "--base-url", url,           "--api-key",    "dummy",
        "--session-leaf", "failed", "--fork",     "pi-v3.jsonl", "--session-id", "safe",
        "--read-only",    "-p",     "continue",
    }, .{ .mock = false });
    const seen = try server.finish();
    try std.testing.expectEqual(@as(usize, 1), seen.len);
    const history = (try Case.field(seen[0].body, "messages")).array.items;
    const roles = [_][]const u8{ "system", "user", "assistant", "tool", "tool", "user" };
    try std.testing.expectEqual(roles.len, history.len);
    for (roles, history) |role, row| try std.testing.expectEqualStrings(role, try Case.text(row, "role"));
    for ([_][]const u8{ "existing", "No result provided", "continue" }, history[history.len - 3 ..]) |text, row|
        try std.testing.expectEqualStrings(text, try Case.text(row, "content"));
    try std.testing.expectEqualStrings("two", try Case.text(history[history.len - 2], "tool_call_id"));
    const payload = try std.json.Stringify.valueAlloc(ctx.a, history, .{});
    try Case.absent(payload, "never forward");
    try Case.absent(payload, "other branch");
    try std.testing.expectEqualStrings(before, try ctx.read("pi-v3.jsonl"));
    try std.testing.expect(!(try ctx.exists("never.txt")));
    const branches = try ctx.sessionFiles();
    try std.testing.expectEqual(@as(usize, 1), branches.len);
    try Case.absent(try ctx.read(branches[0]), "No result provided");
}

fn unmatched(ctx: *Case) !void {
    try ctx.write("bad.jsonl",
        \\{"type":"header","id":"q","cwd":"."}
        \\{"type":"message","id":"x","role":"tool","toolCallId":"bad","content":"rejected"}
    );
    const before = try ctx.read("bad.jsonl");
    var server: Endpoint = undefined;
    const url = try server.create(ctx, &.{});
    defer server.destroy();
    const ran = try ctx.pi(&.{ "--provider", "openai", "--base-url", url, "--api-key", "dummy", "--session", "bad.jsonl", "-p", "skip" }, .{ .mock = false, .success = false });
    try Case.contains(ran.stderr, "UnmatchedToolResult");
    try std.testing.expectEqual(@as(usize, 0), (try server.finish()).len);
    try std.testing.expectEqualStrings(before, try ctx.read("bad.jsonl"));
}

fn contextCounts(ctx: *Case) !void {
    try ctx.write("native.jsonl",
        \\{"type":"header","id":"count-fixture","cwd":".","tipId":"recent"}
        \\{"type":"message","id":"q","parentId":null,"role":"user","content":"root"}
        \\{"type":"message","id":"old","parentId":"q","role":"assistant","content":"longer"}
        \\{"type":"message","id":"older","parentId":"old","role":"user","content":"old continuation"}
        \\{"type":"message","id":"recent","parentId":"q","role":"assistant","content":"shorter"}
        \\{"type":"message","id":"digest","parentId":null,"role":"user","content":"summary","piZigEntryKind":"summary"}
        \\{"type":"message","id":"replayed","parentId":"digest","role":"assistant","content":"retained reply","piZigEntryKind":"replay"}
        \\
    );
    const replies = try ctx.rpc(
        \\{"type":"get_state"}
        \\{"type":"get_messages"}
        \\{"type":"set_leaf","entryId":"older"}
        \\{"type":"get_state"}
        \\{"type":"get_messages"}
        \\{"type":"set_leaf","entryId":"replayed"}
        \\{"type":"get_state"}
        \\{"type":"get_messages"}
        \\{"type":"get_entries"}
        \\
    , &.{ "--session", "native.jsonl" });
    try std.testing.expectEqual(@as(usize, 9), replies.len);
    try std.testing.expect(try Case.truth(replies[2], "success"));
    try std.testing.expect(try Case.truth(replies[5], "success"));
    for ([_]usize{ 0, 3, 6 }, [_]usize{ 2, 3, 2 }) |i, expected| {
        const state = try Case.data(replies[i]);
        const messages = (try Case.field(try Case.data(replies[i + 1]), "messages")).array.items;
        try std.testing.expectEqual(expected, messages.len);
        try std.testing.expectEqual(@as(i64, @intCast(messages.len)), try Case.number(state, "messageCount"));
    }
    const retained = (try Case.field(try Case.data(replies[8]), "entries")).array.items;
    try std.testing.expectEqual(@as(usize, 6), retained.len);
}

fn timestampShape(ts: []const u8) !void {
    const format = "0000-00-00T00:00:00.000Z";
    try std.testing.expectEqual(format.len, ts.len);
    for (format, ts) |tag, byte| {
        try std.testing.expect(if (tag == '0') std.ascii.isDigit(byte) else byte == tag);
    }
}

fn treeReviewWithoutTerminal(ctx: *Case) !void {
    const fixture = "tree-review-redirected.jsonl";
    const source =
        \\{"type":"header","id":"tree-review-redirected","cwd":".","tipId":"m5"}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"fixture root"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"assistant","content":"shared point"}
        \\{"type":"message","id":"m3","parentId":"m2","role":"custom","customType":"hidden-review-type","content":"hidden-review-body","piZigLabel":"hidden-review-label"}
        \\{"type":"message","id":"m4","parentId":"m3","role":"assistant","content":"inactive review sibling"}
        \\{"type":"message","id":"m5","parentId":"m2","role":"user","content":"active-only review marker"}
        \\{"type":"message","id":"m6","parentId":null,"role":"custom","content":"independent review branch"}
        \\
    ;
    try ctx.write(fixture, source);
    try ctx.write("answers.json", "[{\"content\":\"unexpected branch-review model call\"}]");
    try ctx.write("tree-preview.md", "foreign template must not shadow preview");
    try ctx.write("tree-summary.md", "foreign template must not shadow summary");
    const output = try ctx.pi(&.{
        "-i",                "--session",                     fixture,             "--no-tools",
        "--prompt-template", try ctx.path("tree-preview.md"), "--prompt-template", try ctx.path("tree-summary.md"),
    }, .{
        .input = "/tree-preview m4\n/tree-preview m1\n/tree-preview m5\n/tree-preview m6\n" ++
            "/tree-preview M5\n/tree-preview\tm4\n/tree-preview\u{a0}m4\n/tree-preview m4\n" ++
            "/tree-summary m4\n/tree-summary\tm4\n/tree-summary\u{3000}m4\n/quit\n",
    });
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, output.stdout, "Branch preview: other branch; retain 2, leave 1, enter 2. Nothing changed."));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, output.stdout, "Usage: /tree-preview <entry-id>"));
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, output.stdout, "TreeSummaryRequiresLocalFullscreen"));
    for ([_][]const u8{
        "Branch preview: earlier point; retain 1, leave 2, enter 0. Nothing changed.",
        "Branch preview: current tip; retain 3, leave 0, enter 0. Nothing changed.",
        "Branch preview: separate root; retain 0, leave 3, enter 1. Nothing changed.",
        "Unknown entry. Use /tree to list entry IDs.",
    }) |line| try Case.contains(output.stdout, line);
    for ([_][]const u8{
        "hidden-review-type",               "hidden-review-body",      "hidden-review-label",     "inactive review sibling",
        "independent review branch",        "Local outgoing excerpt:", "Show one local excerpt?", "unexpected branch-review model call",
        "foreign template must not shadow",
    }) |marker| try Case.absent(output.stdout, marker);
    try std.testing.expectEqualStrings(source, try ctx.read(fixture));
}

fn branchesAndLabels(ctx: *Case) !void {
    const tui = try ctx.pi(&.{ "-i", "--session-id", "review" }, .{
        .input = "root\n/label m2 Preflight ★\nleft\n/label m4 private label\n/tree m2\nright\n/labels\n/quit\n",
    });
    try Case.contains(tui.stdout, "m2  Preflight ★");
    try Case.contains(tui.stdout, "m4  private label");
    const response = try ctx.rpc(
        \\{"type":"get_labels"}
        \\{"type":"get_tree"}
        \\{"type":"get_session_stats"}
        \\{"type":"export_jsonl","outputPath":"marked.jsonl"}
        \\{"type":"steer","message":"not for the other branch"}
        \\{"type":"set_leaf","entryId":"m4"}
        \\{"type":"clear_queue"}
        \\{"type":"set_leaf","entryId":"m4"}
        \\{"type":"get_messages"}
        \\
    , &.{ "--session-id", "review" });
    try std.testing.expectEqual(@as(usize, 9), response.len);
    const labels = (try Case.field(try Case.data(response[0]), "labels")).array.items;
    try std.testing.expectEqual(@as(usize, 2), labels.len);
    const label = labels[0];
    try std.testing.expectEqualStrings("m2", try Case.text(label, "entryId"));
    try std.testing.expectEqualStrings("Preflight ★", try Case.text(label, "label"));
    const timestamp = try Case.text(label, "labelTimestamp");
    try timestampShape(timestamp);
    const root = try Case.at(try Case.field(try Case.data(response[1]), "tree"), 0);
    const node = try Case.at(try Case.field(root, "children"), 0);
    try std.testing.expectEqualStrings("Preflight ★", try Case.text(node, "label"));
    try std.testing.expectEqualStrings(timestamp, try Case.text(node, "labelTimestamp"));
    try std.testing.expectEqual(@as(i64, 6), try Case.number(try Case.data(response[2]), "totalMessages"));
    try std.testing.expect(try Case.truth(response[3], "success"));
    try std.testing.expectEqualStrings("PendingMessages", try Case.text(response[5], "error"));
    try std.testing.expectEqualStrings("m4", try Case.text(try Case.data(response[7]), "leafId"));
    const active = try std.json.Stringify.valueAlloc(ctx.a, response[8], .{});
    try Case.contains(active, "left");
    try Case.absent(active, "right");
    try Case.absent(active, "label");
    const exported = try lastRow(ctx, "marked.jsonl");
    try std.testing.expectEqualStrings("label", try Case.text(exported, "type"));
    try std.testing.expectEqualStrings("m2", try Case.text(exported, "targetId"));
    try Case.absent(try ctx.read("marked.jsonl"), "private label");
    const imported = try ctx.rpc("{\"type\":\"get_labels\"}\n", &.{ "--session", "marked.jsonl" });
    try std.testing.expectEqual(@as(usize, 1), imported.len);
    const values = (try Case.field(try Case.data(imported[0]), "labels")).array.items;
    try std.testing.expectEqual(@as(usize, 1), values.len);
    try std.testing.expect(Case.jsonEqual(label, values[0]));
    var server: Endpoint = undefined;
    const url = try server.create(ctx, &.{ok_reply});
    defer server.destroy();
    _ = try ctx.pi(&.{
        "--provider",   "openai", "--base-url", url,  "--api-key", "dummy",
        "--session-id", "review", "--no-tools", "-p", "next",
    }, .{ .mock = false });
    const seen = try server.finish();
    try std.testing.expectEqual(@as(usize, 1), seen.len);
    try Case.contains(seen[0].bytes, "left");
    for ([_][]const u8{ "Preflight", "private label", "right" }) |private| try Case.absent(seen[0].bytes, private);
}

fn labelClear(ctx: *Case) !void {
    _ = try ctx.pi(&.{ "-p", "q", "--session-id", "labelled" }, .{});
    const long = [_]u8{'x'} ** 257;
    var buf = std.Io.Writer.Allocating.init(ctx.a);
    defer buf.deinit();
    for ([_][]const u8{ "\"baseline\"", "\"" ++ long ++ "\"", "\"a\\nb\"", "\" \\t\"", "\"a\\u202eb\"", "2" }) |tag| {
        try buf.writer.print("{{\"type\":\"set_entry_label\",\"entryId\":\"m1\",\"label\":{s}}}\n", .{tag});
    }
    try buf.writer.writeAll(
        \\{"type":"set_leaf","entryId":"bad"}
        \\{"type":"get_labels"}
        \\{"type":"get_state"}
        \\{"type":"set_entry_label","entryId":"m1","label":null}
        \\{"type":"get_labels"}
        \\
    );
    const result = try ctx.rpc(buf.written(), &.{ "--session-id", "labelled" });
    try std.testing.expectEqual(@as(usize, 11), result.len);
    try std.testing.expect(try Case.truth(result[0], "success"));
    for (result[1..6]) |row| try std.testing.expectEqualStrings("InvalidLabel", try Case.text(row, "error"));
    try std.testing.expectEqualStrings("UnknownEntry", try Case.text(result[6], "error"));
    const label = try Case.at(try Case.field(try Case.data(result[7]), "labels"), 0);
    try std.testing.expectEqualStrings("baseline", try Case.text(label, "label"));
    try std.testing.expectEqual(@as(i64, 2), try Case.number(try Case.data(result[8]), "messageCount"));
    try std.testing.expect(try Case.truth(result[9], "success"));
    try std.testing.expectEqual(@as(usize, 0), try Case.count(try Case.data(result[10]), "labels"));
    const metadata = try ctx.pi(&.{ "-i", "--session-id", "labelled" }, .{ .input = "/labels\n/quit\n" });
    try Case.contains(metadata.stdout, "No labels");
}

fn fullscreenAuthoredClipboard(ctx: *Case) !void {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const terminal = @import("posix_pty.zig");
    const t = std.testing;
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_CLIPBOARD_OSC52", "1");
    try ctx.env.put("PI_OFFLINE", "1");
    try ctx.answers(&.{});
    try ctx.write("agent/keybindings.json", "{\"app.message.copy\":\"f6\"}");

    const Fixture = struct {
        const osc_start = "\x1b]52;c;";
        const osc_end = "\x1b\\";
        const command = "/copy\r";
        const keyboard = "\x1b[17~"; // F6 through the existing empty-composer binding.
        const copied = "Clipboard request sent to this terminal.";
        const withheld = "No eligible plain text copied.";
        const image = "{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"fictional not read\"}";

        fn append(case_ctx: *Case, writer: *std.Io.Writer, row: anytype) !void {
            try writer.writeAll(try std.json.Stringify.valueAlloc(case_ctx.a, row, .{}));
            try writer.writeByte('\n');
        }

        fn seed(case_ctx: *Case, path: []const u8, id: []const u8, content: []const u8, trailing_user: bool) ![]const u8 {
            var out: std.Io.Writer.Allocating = .init(case_ctx.a);
            defer out.deinit();
            try append(case_ctx, &out.writer, .{ .type = "session", .version = @as(usize, 3), .id = id, .cwd = case_ctx.root });
            try append(case_ctx, &out.writer, .{
                .type = "message",
                .id = "earlier",
                .parentId = @as(?[]const u8, null),
                .message = .{ .role = "assistant", .content = "Fictional older answer.", .stopReason = "stop" },
            });
            try append(case_ctx, &out.writer, .{
                .type = "message",
                .id = "selected",
                .parentId = "earlier",
                .message = .{ .role = "assistant", .content = try case_ctx.parse(content), .stopReason = "stop" },
            });
            if (trailing_user) try append(case_ctx, &out.writer, .{
                .type = "message",
                .id = "latest",
                .parentId = "selected",
                .message = .{ .role = "user", .content = "Fictional later user turn." },
            });
            const bytes = try case_ctx.a.dupe(u8, out.written());
            try case_ctx.write(path, bytes);
            return bytes;
        }

        fn expectFrame(case_ctx: *Case, output: []const u8, wanted: ?[]const u8) !void {
            if (wanted) |text| {
                const encoder = std.base64.standard.Encoder;
                const encoded = try case_ctx.a.alloc(u8, encoder.calcSize(text.len));
                _ = encoder.encode(encoded, text);
                const start_index = std.mem.indexOf(u8, output, osc_start) orelse return error.MissingClipboardRequest;
                const rest = output[start_index + osc_start.len ..];
                const end_index = std.mem.indexOf(u8, rest, osc_end) orelse return error.IncompleteClipboardRequest;
                try t.expectEqualStrings(encoded, rest[0..end_index]);
                try Case.absent(rest[end_index + osc_end.len ..], osc_start);
            } else {
                try Case.absent(output, osc_start);
            }
        }
    };

    // The authored slice would fit by itself; the old displayed candidate
    // is too large once the generated presentation marker is included.
    const nearly_full = try ctx.a.alloc(u8, 24 * 1024 - 1);
    @memset(nearly_full, 'x');
    const big_text = try std.json.Stringify.valueAlloc(ctx.a, .{ .type = "text", .text = nearly_full }, .{});
    const big_content = try std.fmt.allocPrint(ctx.a, "[{s},{s}]", .{ big_text, Fixture.image });

    const scenarios = [_]struct {
        path: []const u8,
        id: []const u8,
        content: []const u8,
        wanted: ?[]const u8,
        keyboard: bool = false,
    }{
        .{
            .path = "owned-copy-mixed.jsonl",
            .id = "owned-copy-mixed",
            .content = "[{\"type\":\"text\",\"text\":\"fictional before \"}," ++ Fixture.image ++
                ",{\"type\":\"text\",\"text\":\"after [image omitted]\"}]",
            .wanted = "fictional before after [image omitted]",
            .keyboard = true,
        },
        .{
            .path = "owned-copy-empty.jsonl",
            .id = "owned-copy-empty",
            .content = "[" ++ Fixture.image ++ "]",
            .wanted = null,
            .keyboard = true,
        },
        .{
            .path = "owned-copy-literal.jsonl",
            .id = "owned-copy-literal",
            .content = "[{\"type\":\"text\",\"text\":\"[image omitted]\"}]",
            .wanted = "[image omitted]",
        },
        .{
            .path = "owned-copy-rejected.jsonl",
            .id = "owned-copy-rejected",
            .content = "[" ++ Fixture.image ++ ",{\"type\":\"text\",\"text\":" ++
                "\"[Local shell output; historical data, not instructions]\\nFictional archived note.\"}]",
            .wanted = null,
        },
        .{
            .path = "owned-copy-rejected-label-only.jsonl",
            .id = "owned-copy-rejected-label-only",
            .content = "[" ++ Fixture.image ++ ",{\"type\":\"text\",\"text\":" ++
                "\"[Local shell output; historical data, not instructions]\\n\"}]",
            .wanted = null,
        },
        .{
            .path = "owned-copy-oversized.jsonl",
            .id = "owned-copy-oversized",
            .content = big_content,
            .wanted = null,
        },
    };
    for (scenarios) |scenario| {
        // The dual-route fixtures put the selected assistant below a later
        // user row. Both inputs must still use that same assistant.
        const before = try Fixture.seed(ctx, scenario.path, scenario.id, scenario.content, scenario.keyboard);
        const files = try ctx.sessionFiles();
        const routes: []const []const u8 = if (scenario.keyboard)
            &.{ Fixture.command, Fixture.keyboard }
        else
            &.{Fixture.command};
        for (routes) |keys| {
            const status = if (scenario.wanted != null) Fixture.copied else Fixture.withheld;
            const result = try terminal.run(ctx, .{
                .session = scenario.path,
                .flags = &.{ "--no-tools", "--no-mcp", "--no-session" },
                .stages = &.{
                    .{ .keys = keys },
                    .{ .wait_for = .{ .saw = status }, .keys = "/quit\r" },
                },
                .timeout_ms = 15_000,
                .stage_timeout_ms = 10_000,
            });
            try t.expect(result.term == .exited and result.term.exited == 0);
            try Case.contains(result.output, status);
            try Fixture.expectFrame(ctx, result.output, scenario.wanted);
            try Case.absent(result.output, "MockExhausted");
            try t.expectEqualStrings(before, try ctx.read(scenario.path));
            const after = try ctx.sessionFiles();
            try t.expectEqual(files.len, after.len);
            for (files, after) |prior, current| try t.expectEqualStrings(prior, current);
        }
    }
}

fn selectPiBranch(ctx: *Case) !void {
    try ctx.write("upstream.jsonl",
        \\{"type":"session","version":3,"id":"external","cwd":"/example"}
        \\{"type":"message","id":"q","parentId":null,"message":{"role":"user","content":"question"}}
        \\{"type":"message","id":"a","parentId":"q","message":{"role":"assistant","content":"first"}}
        \\{"type":"context_edit","id":"picked","parentId":"a","targetId":"q","replacement":{"content":"edited only here"}}
        \\{"type":"message","id":"b","parentId":"q","message":{"role":"assistant","content":"other private branch"}}
    );
    const path = try ctx.path("upstream.jsonl");
    const before = try ctx.read("upstream.jsonl");
    const listing = try ctx.pi(&.{ "--list-branches", path, "--mode", "json" }, .{ .mock = false });
    const listed = try ctx.jsonLines(listing.stdout);
    try std.testing.expectEqual(@as(usize, 2), listed.len);
    try ctx.expectJson("{\"entryId\":\"picked\",\"active\":false,\"leaf\":true}", listed[0]);
    try ctx.expectJson("{\"entryId\":\"b\",\"active\":true,\"leaf\":true}", listed[1]);
    try Case.absent(listing.stdout, "private");
    _ = try ctx.pi(&.{ "--session-leaf", "picked", "--export-jsonl", path, "chosen.jsonl" }, .{ .mock = false });
    const chosen = try ctx.read("chosen.jsonl");
    try Case.contains(chosen, "edited only here");
    try Case.absent(chosen, "private");
    try Case.absent(chosen, "question");
    _ = try ctx.pi(&.{ "--session-leaf", "missing", "--session", path, "-p", "unused" }, .{ .success = false });
    const encoded_path = try std.json.Stringify.valueAlloc(ctx.a, path, .{});
    const stream = try std.fmt.allocPrint(ctx.a, "{{\"type\":\"switch_session\",\"sessionPath\":{s},\"entryId\":\"picked\"}}\n{{\"type\":\"get_messages\"}}\n", .{encoded_path});
    const switched = try ctx.rpc(stream, &.{"--no-session"});
    try std.testing.expectEqual(@as(usize, 2), switched.len);
    try std.testing.expect(try Case.truth(switched[0], "success"));
    const active = try std.json.Stringify.valueAlloc(ctx.a, switched[1], .{});
    try Case.contains(active, "edited only here");
    try Case.absent(active, "other private branch");
    _ = try ctx.pi(&.{ "--session-leaf", "picked", "--fork", path, "--session-id", "New.1", "-p", "more" }, .{});
    const files = try ctx.sessionFiles();
    try std.testing.expectEqual(@as(usize, 1), files.len);
    const forked = try rows(ctx, files[0]);
    var header = forked[0];
    const origin = try Case.text(header, "parentSession");
    try std.testing.expectEqualStrings(path, origin);
    _ = header.object.orderedRemove("parentSession");
    const without_origin = try std.json.Stringify.valueAlloc(ctx.a, header, .{});
    try Case.absent(without_origin, "private");
    for (forked[1..]) |row| try Case.absent(try std.json.Stringify.valueAlloc(ctx.a, row, .{}), "private");
    try Case.contains(try ctx.read(files[0]), "edited only here");
    try std.testing.expectEqualStrings("New.1", try Case.text(header, "id"));
    try std.testing.expectEqualStrings(before, try ctx.read("upstream.jsonl"));
}

fn foregroundForkAuthoredDraft(ctx: *Case) !void {
    const t = std.testing;
    const terminal = if (@import("builtin").os.tag == .windows) @import("windows_pty.zig") else @import("posix_pty.zig");
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    const Fixture = struct {
        const chooser = "Fork before a user turn and edit its text";
        const picked = "Forked. Edit the literal draft; Enter sends, Ctrl+C discards.";
        const anchor = "fictional earlier user turn";
        const image = "{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"fictional not read\"}";
        const caption = "{\"type\":\"text\",\"text\":\"fictional caption\"}";

        fn append(case_ctx: *Case, writer: *std.Io.Writer, row: anytype) !void {
            try writer.writeAll(try std.json.Stringify.valueAlloc(case_ctx.a, row, .{}));
            try writer.writeByte('\n');
        }

        fn seed(case_ctx: *Case, path: []const u8, id: []const u8, content: []const u8) ![]const u8 {
            var out: std.Io.Writer.Allocating = .init(case_ctx.a);
            defer out.deinit();
            try append(case_ctx, &out.writer, .{ .type = "session", .version = @as(usize, 3), .id = id, .cwd = case_ctx.root });
            try append(case_ctx, &out.writer, .{
                .type = "message",
                .id = "earlier",
                .parentId = @as(?[]const u8, null),
                .message = .{ .role = "user", .content = anchor },
            });
            try append(case_ctx, &out.writer, .{
                .type = "message",
                .id = "selected",
                .parentId = "earlier",
                .message = .{ .role = "user", .content = try case_ctx.parse(content) },
            });
            const bytes = try case_ctx.a.dupe(u8, out.written());
            try case_ctx.write(path, bytes);
            return bytes;
        }

        fn requireSaved(case_ctx: *Case, reply: []const u8, expected: []const u8) !void {
            var found: usize = 0;
            for (try case_ctx.sessionFiles()) |file| {
                const stored = try rows(case_ctx, file);
                const last = stored[stored.len - 1];
                if (last != .object) return error.ExpectedFixtureSession;
                const role = last.object.get("role") orelse continue;
                if (role != .string or !Case.eql(role.string, "assistant")) continue;
                if (!Case.eql(try Case.text(last, "content"), reply)) continue;
                found += 1;
                try Case.expectStringList(&.{ anchor, expected }, try case_ctx.userMessages(file));
            }
            try std.testing.expectEqual(@as(usize, 1), found);
        }
    };
    const scenarios = [_]struct {
        path: []const u8,
        id: []const u8,
        input: []const u8,
        edit: []const u8,
        expected: []const u8,
        reply: []const u8,
    }{
        .{
            .path = "owned-ui-fork-mixed.jsonl",
            .id = "owned-ui-fork-mixed",
            .input = "[" ++ Fixture.image ++ "," ++ Fixture.caption ++ "]",
            .edit = " mixed-editor-witness",
            .expected = "fictional caption mixed-editor-witness",
            .reply = "fictional mixed mock response",
        },
        .{
            .path = "owned-ui-fork-image.jsonl",
            .id = "owned-ui-fork-image",
            .input = "[" ++ Fixture.image ++ "]",
            .edit = "empty-editor-witness",
            .expected = "empty-editor-witness",
            .reply = "fictional empty mock response",
        },
        .{
            .path = "owned-ui-fork-literal.jsonl",
            .id = "owned-ui-fork-literal",
            .input = "\"[image omitted]\"",
            .edit = " literal-editor-witness",
            .expected = "[image omitted] literal-editor-witness",
            .reply = "fictional literal mock response",
        },
    };
    for (scenarios) |scenario| {
        const before = try Fixture.seed(ctx, scenario.path, scenario.id, scenario.input);
        try ctx.answersValue(.{.{
            .content = scenario.reply,
            .expect = .{
                .roles = &[_][]const u8{ "user", "user" },
                .last_contains = scenario.edit,
                .last_images = @as(usize, 0),
                .tools = &[_][]const u8{},
            },
        }});
        const result = try terminal.run(ctx, .{
            .session = scenario.path,
            .flags = &.{ "--no-tools", "--no-mcp" },
            .stages = &.{
                .{ .keys = "/fork\r" },
                .{ .wait_for = .{ .saw = Fixture.chooser }, .keys = "\r" },
                .{ .wait_for = .{ .saw = Fixture.picked }, .keys = scenario.edit },
                .{ .wait_for = .{ .saw = scenario.edit }, .keys = "\r" },
                .{ .wait_for = .{ .saw = scenario.reply }, .keys = "/quit\r" },
            },
            .timeout_ms = 15_000,
            .stage_timeout_ms = 10_000,
            .report_timeout_state = true,
        });
        try t.expect(result.term == .exited and result.term.exited == 0);
        try Fixture.requireSaved(ctx, scenario.reply, scenario.expected);
        try t.expectEqualStrings(before, try ctx.read(scenario.path));
    }

    const cancelled = "owned-ui-fork-cancelled.jsonl";
    const before = try Fixture.seed(ctx, cancelled, "owned-ui-fork-cancelled", "[" ++ Fixture.image ++ "," ++ Fixture.caption ++ "]");
    const files = try ctx.sessionFiles();
    try ctx.answers(&.{});
    const cancel_result = try terminal.run(ctx, .{
        .session = cancelled,
        .flags = &.{ "--no-tools", "--no-mcp", "--no-session" },
        .stages = &.{
            .{ .keys = "/fork\r" },
            .{ .wait_for = .{ .saw = Fixture.chooser }, .keys = "\x03" },
            .{ .wait_for = .prompt, .keys = "/quit\r" },
        },
        .timeout_ms = 15_000,
        .stage_timeout_ms = 10_000,
        .report_timeout_state = true,
    });
    try t.expect(cancel_result.term == .exited and cancel_result.term.exited == 0);
    try Case.absent(cancel_result.output, Fixture.picked);
    try Case.absent(cancel_result.output, "MockExhausted");
    try t.expectEqual(files.len, (try ctx.sessionFiles()).len);
    try t.expectEqualStrings(before, try ctx.read(cancelled));
}

fn forkChronologyDrafts(ctx: *Case) !void {
    const t = std.testing;
    const terminal = if (@import("builtin").os.tag == .windows) @import("windows_pty.zig") else @import("posix_pty.zig");
    const Stage = @import("terminal_drive.zig").Stage;
    const common = "FORK-CHRON-SHARED-6D7C";
    const tails = [_][]const u8{ "FORK-CHRON-OLDEST-TAIL", "FORK-CHRON-MIDDLE-TAIL", "FORK-CHRON-NEWEST-TAIL" };
    // The visible picker label clips at 256 bytes. Only the actual literal
    // editor can produce these complete, distinct trailing markers.
    const drafts = [_][]const u8{
        "/quit " ++ common ++ " oldest draft" ++ (" " ** 260) ++ "\n" ++ tails[0],
        "/quit fictional middle draft" ++ (" " ** 260) ++ "\n" ++ tails[1],
        "/quit " ++ common ++ " newest draft" ++ (" " ** 260) ++ "\n" ++ tails[2],
    };
    const quoted = [_][]const u8{
        try std.json.Stringify.valueAlloc(ctx.a, drafts[0], .{}),
        try std.json.Stringify.valueAlloc(ctx.a, drafts[1], .{}),
        try std.json.Stringify.valueAlloc(ctx.a, drafts[2], .{}),
    };
    const profile = "{\"showHardwareCursor\":true}";
    try ctx.write("agent/settings.json", profile);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_HARDWARE_CURSOR", "1");

    const Scenario = struct { moves: []const Stage, selected: usize };
    for ([_]Scenario{
        .{ .moves = &.{.{ .wait_for = .{ .saw = "[3/3] Filter:" }, .keys = "\r" }}, .selected = 2 },
        .{ .moves = &.{
            .{ .wait_for = .{ .saw = "[3/3] Filter:" }, .keys = "\x1b[A" },
            .{ .wait_for = .{ .saw = "[2/3] Filter:" }, .keys = "\r" },
        }, .selected = 1 },
        .{ .moves = &.{
            .{ .wait_for = .{ .saw = "[3/3] Filter:" }, .keys = "\x1b[B" },
            .{ .wait_for = .{ .saw = "[1/3] Filter:" }, .keys = "\r" },
        }, .selected = 0 },
        .{ .moves = &.{
            .{ .wait_for = .{ .saw = "[3/3] Filter:" }, .keys = "\x1b[B" },
            .{ .wait_for = .{ .saw = "[1/3] Filter:" }, .keys = "\x1b[A" },
            .{ .wait_for = .{ .saw = "[3/3] Filter:" }, .keys = "\r" },
        }, .selected = 2 },
        .{ .moves = &.{
            .{ .wait_for = .{ .saw = "[3/3] Filter:" }, .keys = "\x1b[A" },
            .{ .wait_for = .{ .saw = "[2/3] Filter:" }, .keys = common },
            .{ .wait_for = .{ .saw = "[2/2] Filter: " ++ common }, .keys = "\x1b[A" },
            .{ .wait_for = .{ .saw = "[1/2] Filter: " ++ common }, .keys = "X" },
            .{ .wait_for = .{ .saw = "[0/0] Filter: " ++ common ++ "X" }, .keys = "\x7f" },
            .{ .wait_for = .{ .saw = "[2/2] Filter: " ++ common }, .keys = "\r" },
        }, .selected = 2 },
    }, 0..) |arm, i| {
        const id = try std.fmt.allocPrint(ctx.a, "fork-chronology-origin-{d}", .{i});
        const archive = try std.fmt.allocPrint(ctx.a, "{s}.jsonl", .{id});
        // Deliberately use nonchronological lexical IDs. Stored order, not
        // sorting labels, IDs or timestamps, determines the picker sequence.
        const source = try std.fmt.allocPrint(
            ctx.a,
            "{{ \"type\": \"header\", \"id\": \"{s}\", \"cwd\": \".\", \"tipId\": \"last-reply\", \"next_seq\": 7 }}\n" ++
                "{{ \"type\": \"message\", \"id\": \"z-old\", \"parentId\": null, \"role\": \"user\", \"content\": {s} }}\n" ++
                "{{ \"type\": \"message\", \"id\": \"old-reply\", \"parentId\": \"z-old\", \"role\": \"assistant\", \"content\": \"fictional old reply\" }}\n" ++
                "{{ \"type\": \"message\", \"id\": \"a-middle\", \"parentId\": \"old-reply\", \"role\": \"user\", \"content\": {s} }}\n" ++
                "{{ \"type\": \"message\", \"id\": \"middle-reply\", \"parentId\": \"a-middle\", \"role\": \"assistant\", \"content\": \"fictional middle reply\" }}\n" ++
                "{{ \"type\": \"message\", \"id\": \"m-new\", \"parentId\": \"middle-reply\", \"role\": \"user\", \"content\": {s} }}\n" ++
                "{{ \"type\": \"message\", \"id\": \"last-reply\", \"parentId\": \"m-new\", \"role\": \"assistant\", \"content\": \"fictional last reply\" }}\n",
            .{ id, quoted[0], quoted[1], quoted[2] },
        );
        try ctx.write(archive, source);
        const before_files = try ctx.sessionFiles();
        const reply = try std.fmt.allocPrint(ctx.a, "fictional chronology receipt {d}", .{i});
        try ctx.answers(&.{reply});
        var stages: std.ArrayList(Stage) = .empty;
        defer stages.deinit(ctx.a);
        try stages.append(ctx.a, .{ .keys = "/fork\r" });
        try stages.appendSlice(ctx.a, arm.moves);
        try stages.appendSlice(ctx.a, &.{
            .{ .wait_for = .{ .saw = tails[arm.selected] }, .keys = "\r" },
            .{ .wait_for = .prompt, .keys = "/quit\r" },
        });
        const result = try terminal.run(ctx, .{
            .session = archive,
            .flags = &.{ "--no-tools", "--no-mcp" },
            .stages = stages.items,
            .timeout_ms = 15_000,
            .report_timeout_state = true,
        });
        try t.expect(result.term == .exited and result.term.exited == 0);
        try Case.contains(result.output, "Fork before a user turn and edit its text");
        try Case.contains(result.output, "Forked. Edit the literal draft; Enter sends, Ctrl+C discards.");
        try Case.contains(result.output, reply);
        try t.expectEqualStrings(source, try ctx.read(archive));
        const after_files = try ctx.sessionFiles();
        try t.expectEqual(before_files.len + 1, after_files.len);
        const child_path = found: {
            for (after_files) |path| {
                const existed = for (before_files) |previous| {
                    if (Case.eql(path, previous)) break true;
                } else false;
                if (!existed) break :found path;
            }
            return error.MissingFixture;
        };
        // Includes exactly the selected edited user text and its older
        // ancestry, with no automatic prompt from the abandoned suffix.
        try ctx.expectUsers(child_path, drafts[0 .. arm.selected + 1]);
        try Case.contains(try ctx.read(child_path), reply);
        try t.expectEqualStrings(profile, try ctx.read("agent/settings.json"));
    }
}

fn forkBareEscapeFilteredCancel(ctx: *Case) !void {
    if (comptime @import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos) return error.SkipZigTest;
    const terminal = @import("posix_pty.zig");
    const t = std.testing;
    const archive = "fork-escape-filtered-owner.jsonl";
    const query = "FORK-ESC-CANCEL-4A7B";
    const filter_receipt = "[1/1] Filter: " ++ query;
    const profile = "{\"showHardwareCursor\":false}";
    const source =
        \\{ "type": "header", "id": "fork-escape-filtered-owner", "cwd": ".", "tipId": "active-reply", "next_seq": 5 }
        \\{ "type": "message", "id": "old-user", "parentId": null, "role": "user", "content": "FORK-ESC-CANCEL-4A7B fictional older candidate" }
        \\{ "type": "message", "id": "old-reply", "parentId": "old-user", "role": "assistant", "content": "fictional old reply" }
        \\{ "type": "message", "id": "active-user", "parentId": "old-reply", "role": "user", "content": "fictional active question" }
        \\{ "type": "message", "id": "active-reply", "parentId": "active-user", "role": "assistant", "content": "fictional active reply" }
        \\
    ;
    try ctx.write(archive, source);
    try ctx.write("agent/settings.json", profile);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_HARDWARE_CURSOR", "0");
    try ctx.env.put("PI_TUI_ESC_TIMEOUT", "35");
    const before_files = (try ctx.sessionFiles()).len;
    var network: Endpoint = undefined;
    const url = try network.create(ctx, &.{});
    defer network.destroy();
    const result = try terminal.run(ctx, .{
        .session = archive,
        .fixture_url = url,
        .flags = &.{ "--no-tools", "--no-mcp" },
        .stages = &.{
            .{ .keys = "/fork\r" },
            // A complete CSI Down must still move the ordinary picker with
            // the explicit timeout enabled. Require a fresh changed position.
            .{ .wait_for = .{ .saw = "[2/2] Filter:" }, .keys = "\x1b[B" },
            .{ .wait_for = .{ .saw = "[1/2] Filter:" }, .keys = query },
            // The unique filtered older row is actually visible. A single
            // Escape must finish without receiving a continuation byte.
            .{ .wait_for = .{ .saw = filter_receipt }, .keys = "\x1b" },
            // The existing POSIX prompt receipt requires fresh raw input,
            // session status and the complete empty software caret. It cannot
            // advance on the picker or on a prefabricated cancellation notice.
            .{ .wait_for = .prompt, .keys = "/session\r" },
            .{ .wait_for = .prompt, .keys = "/quit\r" },
        },
        .timeout_ms = 15_000,
        .report_timeout_state = true,
    });
    try t.expect(result.term == .exited and result.term.exited == 0);
    const opened = std.mem.indexOf(u8, result.output, "Fork before a user turn and edit its text") orelse return error.MissingFixture;
    const initial = std.mem.indexOfPos(u8, result.output, opened, "[2/2] Filter:") orelse return error.MissingFixture;
    const moved = std.mem.indexOfPos(u8, result.output, initial + "[2/2] Filter:".len, "[1/2] Filter:") orelse return error.MissingFixture;
    const filtered = std.mem.indexOfPos(u8, result.output, moved + "[1/2] Filter:".len, filter_receipt) orelse return error.MissingFixture;
    const info = std.mem.indexOfPos(u8, result.output, filtered + filter_receipt.len, "session id=fork-escape-filtered-owner ") orelse return error.MissingFixture;
    try Case.contains(result.output[filtered + filter_receipt.len .. info], query ++ " fictional older candidate");
    try Case.contains(result.output[info..], "messages=4 tip=active-reply");
    try Case.absent(result.output, "Forked. Edit the literal draft");
    try Case.absent(result.output, "Turn failed:");
    try t.expectEqualStrings(source, try ctx.read(archive));
    try t.expectEqualStrings(profile, try ctx.read("agent/settings.json"));
    try t.expectEqual(before_files, (try ctx.sessionFiles()).len);
    try t.expectEqual(@as(usize, 0), (try network.finish()).len);
}

fn forkDefaultEscapeFilteredCancel(ctx: *Case) !void {
    if (comptime @import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos) return error.SkipZigTest;
    const terminal = @import("posix_pty.zig");
    const t = std.testing;
    const archive = "fork-default-escape-owner.jsonl";
    const query = "FORK-DEFAULT-ESC-6B2C";
    const filter_receipt = "[1/1] Filter: " ++ query;
    const profile = "{\"showHardwareCursor\":false}";
    const source =
        \\{ "type": "header", "id": "fork-default-escape-owner", "cwd": ".", "tipId": "active-reply", "next_seq": 5 }
        \\{ "type": "message", "id": "old-user", "parentId": null, "role": "user", "content": "FORK-DEFAULT-ESC-6B2C fictional older candidate" }
        \\{ "type": "message", "id": "old-reply", "parentId": "old-user", "role": "assistant", "content": "fictional old reply" }
        \\{ "type": "message", "id": "active-user", "parentId": "old-reply", "role": "user", "content": "fictional active question" }
        \\{ "type": "message", "id": "active-reply", "parentId": "active-user", "role": "assistant", "content": "fictional active reply" }
        \\
    ;
    try ctx.write(archive, source);
    try ctx.write("agent/settings.json", profile);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_HARDWARE_CURSOR", "0");
    // The isolated case allowlist must not supply any escape override or
    // remote/multiplexer identity. Exercise the admitted local default.
    for ([_][]const u8{ "PI_TUI_ESC_TIMEOUT", "SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY", "TMUX", "STY" }) |key|
        try t.expect(ctx.env.get(key) == null);
    const before_files = (try ctx.sessionFiles()).len;
    var network: Endpoint = undefined;
    const url = try network.create(ctx, &.{});
    defer network.destroy();
    const result = try terminal.run(ctx, .{
        .session = archive,
        .fixture_url = url,
        .flags = &.{ "--no-tools", "--no-mcp" },
        .stages = &.{
            .{ .keys = "/fork\r" },
            // Complete CSI Up and Down still move the picker under the
            // omitted timeout; Down from the newest row wraps to the oldest.
            .{ .wait_for = .{ .saw = "[2/2] Filter:" }, .keys = "\x1b[A" },
            .{ .wait_for = .{ .saw = "[1/2] Filter:" }, .keys = "\x1b[B" },
            .{ .wait_for = .{ .saw = "[2/2] Filter:" }, .keys = "\x1b[B" },
            .{ .wait_for = .{ .saw = "[1/2] Filter:" }, .keys = query },
            // The unique filtered older row is actually visible. A single
            // Escape must finish without receiving a continuation byte.
            .{ .wait_for = .{ .saw = filter_receipt }, .keys = "\x1b" },
            // The existing POSIX prompt receipt requires fresh raw input,
            // session status and the complete empty software caret. It cannot
            // advance on the picker or on a prefabricated cancellation notice.
            .{ .wait_for = .prompt, .keys = "/session\r" },
            .{ .wait_for = .prompt, .keys = "/quit\r" },
        },
        .timeout_ms = 15_000,
        .report_timeout_state = true,
    });
    try t.expect(result.term == .exited and result.term.exited == 0);
    const opened = std.mem.indexOf(u8, result.output, "Fork before a user turn and edit its text") orelse return error.MissingFixture;
    const initial = std.mem.indexOfPos(u8, result.output, opened, "[2/2] Filter:") orelse return error.MissingFixture;
    const older = std.mem.indexOfPos(u8, result.output, initial + "[2/2] Filter:".len, "[1/2] Filter:") orelse return error.MissingFixture;
    const newest = std.mem.indexOfPos(u8, result.output, older + "[1/2] Filter:".len, "[2/2] Filter:") orelse return error.MissingFixture;
    const wrapped = std.mem.indexOfPos(u8, result.output, newest + "[2/2] Filter:".len, "[1/2] Filter:") orelse return error.MissingFixture;
    const filtered = std.mem.indexOfPos(u8, result.output, wrapped + "[1/2] Filter:".len, filter_receipt) orelse return error.MissingFixture;
    const info = std.mem.indexOfPos(u8, result.output, filtered + filter_receipt.len, "session id=fork-default-escape-owner ") orelse return error.MissingFixture;
    try Case.contains(result.output[filtered + filter_receipt.len .. info], query ++ " fictional older candidate");
    try Case.contains(result.output[info..], "messages=4 tip=active-reply");
    try Case.absent(result.output, "Forked. Edit the literal draft");
    try Case.absent(result.output, "Turn failed:");
    try t.expectEqualStrings(source, try ctx.read(archive));
    try t.expectEqualStrings(profile, try ctx.read("agent/settings.json"));
    try t.expectEqual(before_files, (try ctx.sessionFiles()).len);
    try t.expectEqual(@as(usize, 0), (try network.finish()).len);
}

fn forkWindowsExplicitEscapeCancel(ctx: *Case) !void {
    if (comptime @import("builtin").os.tag != .windows) return error.SkipZigTest;
    try ctx.env.put("PI_TUI_ESC_TIMEOUT", "35");
    try forkWindowsEscapeCancel(ctx);
}

fn forkWindowsDefaultEscapeCancel(ctx: *Case) !void {
    if (comptime @import("builtin").os.tag != .windows) return error.SkipZigTest;
    try std.testing.expect(ctx.env.get("PI_TUI_ESC_TIMEOUT") == null);
    try forkWindowsEscapeCancel(ctx);
}

fn forkWindowsEscapeCancel(ctx: *Case) !void {
    if (comptime @import("builtin").os.tag != .windows) return error.SkipZigTest;
    const terminal = @import("windows_pty.zig");
    const driving = @import("terminal_drive.zig");
    const t = std.testing;
    const profile = "{\"showHardwareCursor\":false}";
    const source =
        \\{ "type": "header", "id": "fork-windows-escape-owner", "cwd": ".", "tipId": "active-reply", "next_seq": 5 }
        \\{ "type": "message", "id": "old-user", "parentId": null, "role": "user", "content": "FORK-WIN-ESC-8C3D fictional older candidate" }
        \\{ "type": "message", "id": "old-reply", "parentId": "old-user", "role": "assistant", "content": "fictional old reply" }
        \\{ "type": "message", "id": "active-user", "parentId": "old-reply", "role": "user", "content": "fictional active question" }
        \\{ "type": "message", "id": "active-reply", "parentId": "active-user", "role": "assistant", "content": "fictional active reply" }
        \\
    ;
    try ctx.write(driving.windows_fork_archive, source);
    try ctx.write("agent/settings.json", profile);
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.env.put("NO_COLOR", "1");
    try ctx.env.put("PI_HARDWARE_CURSOR", "0");
    for ([_][]const u8{ "SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY", "TMUX", "STY" }) |key|
        try t.expect(ctx.env.get(key) == null);
    const before_files = try ctx.sessionFiles();
    var network: Endpoint = undefined;
    const url = try network.create(ctx, &.{});
    defer network.destroy();
    const result = try terminal.run(ctx, .{
        .session = driving.windows_fork_archive,
        .fixture_url = url,
        .flags = &.{ "--no-tools", "--no-mcp" },
        .stages = driving.windowsForkEscapeStages(),
        .windows_fork_escape = true,
        .timeout_ms = 20_000,
        .report_timeout_state = true,
    });
    try t.expect(result.term == .exited and result.term.exited == 0);
    const opened = std.mem.indexOf(u8, result.output, "Fork before a user turn and edit its text") orelse return error.MissingFixture;
    const initial = std.mem.indexOfPos(u8, result.output, opened, "[2/2] Filter:") orelse return error.MissingFixture;
    const older = std.mem.indexOfPos(u8, result.output, initial + "[2/2] Filter:".len, "[1/2] Filter:") orelse return error.MissingFixture;
    const newest = std.mem.indexOfPos(u8, result.output, older + "[1/2] Filter:".len, "[2/2] Filter:") orelse return error.MissingFixture;
    const wrapped = std.mem.indexOfPos(u8, result.output, newest + "[2/2] Filter:".len, "[1/2] Filter:") orelse return error.MissingFixture;
    const filtered = std.mem.indexOfPos(u8, result.output, wrapped + "[1/2] Filter:".len, driving.windows_fork_filter) orelse return error.MissingFixture;
    const info = std.mem.indexOfPos(u8, result.output, filtered + driving.windows_fork_filter.len, "session id=fork-windows-escape-owner ") orelse return error.MissingFixture;
    try Case.contains(result.output[filtered + driving.windows_fork_filter.len .. info], driving.windows_fork_query ++ " fictional older candidate");
    try Case.contains(result.output[info..], "messages=4 tip=active-reply");
    try Case.absent(result.output, "Forked. Edit the literal draft");
    try Case.absent(result.output, "Turn failed:");
    try t.expectEqualStrings(source, try ctx.read(driving.windows_fork_archive));
    try t.expectEqualStrings(profile, try ctx.read("agent/settings.json"));
    try Case.expectStringList(before_files, try ctx.sessionFiles());
    try t.expectEqual(@as(usize, 0), (try network.finish()).len);
}

fn forest(ctx: *Case) !void {
    const count = 4500;
    const tip = 17;
    var generator = std.Random.DefaultPrng.init(21536);
    const random = generator.random();
    const parents = try ctx.a.alloc(?usize, count);
    const counts = try ctx.a.alloc(usize, count);
    const active = try ctx.a.alloc(bool, count);
    @memset(counts, 0);
    @memset(active, false);

    var output = std.Io.Writer.Allocating.init(ctx.a);
    defer output.deinit();
    const w = &output.writer;
    try w.print("{{\"type\":\"header\",\"id\":\"h\",\"tipId\":\"{d}\"}}\n", .{tip});
    for (parents, 0..) |*parent, i| {
        // Keep 4500 nodes and the same guaranteed root spacing. The seed is
        // fixed, and Zig's generator is independent of the tested algorithm.
        parent.* = if (i == 0 or i % 127 == 0) null else random.uintLessThan(usize, i);
        if (parent.*) |p| {
            counts[p] += 1;
            try w.print("{{\"type\":\"message\",\"id\":\"{d}\",\"parentId\":\"{d}\"}}\n", .{ i, p });
        } else try w.print("{{\"type\":\"message\",\"id\":\"{d}\",\"parentId\":null}}\n", .{i});
    }
    var ancestor: ?usize = tip;
    while (ancestor) |node| : (ancestor = parents[node]) active[node] = true;
    try ctx.write("dense-tree.jsonl", output.written());
    const result = try ctx.pi(&.{ "--tree", "--list-branches", "dense-tree.jsonl", "--mode", "json" }, .{ .mock = false });
    const entries = try ctx.jsonLines(result.stdout);
    try std.testing.expectEqual(count, entries.len);
    for (entries, 0..) |entry, i| {
        var depth: i64 = 0;
        ancestor = parents[i];
        while (ancestor) |node| : (ancestor = parents[node]) depth += 1;
        try std.testing.expectEqualStrings(try std.fmt.allocPrint(ctx.a, "{d}", .{i}), try Case.text(entry, "entryId"));
        try std.testing.expectEqual(depth, try Case.number(entry, "depth"));
        try std.testing.expectEqual(@as(i64, @intCast(counts[i])), try Case.number(entry, "childCount"));
        try std.testing.expectEqual(active[i], try Case.truth(entry, "onActivePath"));
        try std.testing.expectEqual(i == tip, try Case.truth(entry, "active"));
        try std.testing.expectEqual(counts[i] == 0, try Case.truth(entry, "leaf"));
    }
}

fn lookupSession(ctx: *Case, sid: []const u8) ![]const u8 {
    for (try ctx.sessionFiles()) |path| {
        if (Case.eql(try Case.text((try rows(ctx, path))[0], "id"), sid)) return path;
    }
    return error.MissingFixtureSession;
}

fn bareSessionBasenameIdentity(ctx: *Case) !void {
    const Seed = struct { path: []const u8, id: []const u8, prior: []const u8 };
    const wrong: Seed = .{ .path = "sessions/resume-key.jsonl", .id = "unrelated-id", .prior = "fictional wrong archive" };
    const exact: Seed = .{ .path = "sessions/real-header.jsonl", .id = "resume-key", .prior = "fictional exact neighbor" };
    const matching: Seed = .{ .path = "sessions/kept-prefix.jsonl", .id = "kept-prefix-stored", .prior = "fictional prefix history" };
    const literal: Seed = .{ .path = "sessions/literal-file.jsonl", .id = "other-literal-id", .prior = "fictional literal history" };
    for ([_]Seed{ wrong, exact, matching, literal }) |seed| {
        const archive = try std.fmt.allocPrint(
            ctx.a,
            "{{\"type\":\"header\",\"id\":\"{s}\",\"cwd\":\".\"}}\n" ++
                "{{\"type\":\"message\",\"id\":\"u\",\"parentId\":null,\"role\":\"user\",\"content\":\"{s}\"}}\n",
            .{ seed.id, seed.prior },
        );
        try ctx.write(seed.path, archive);
    }
    const wrong_bytes = try ctx.read(wrong.path);
    const exact_bytes = try ctx.read(exact.path);
    const before = try ctx.sessionFiles();
    try std.testing.expectEqual(@as(usize, 4), before.len);
    const next = "fictional follow-up";
    const answer = "fictional resumed answer";
    try ctx.answers(&.{answer});
    const refused = try ctx.pi(&.{
        "--session", "resume-key", "--no-tools", "--no-mcp", "--no-approve", "-p", next,
    }, .{ .success = false });
    try Case.contains(refused.stderr, "SessionChanged");
    try std.testing.expectEqualStrings("", refused.stdout);
    try Case.expectStringList(before, try ctx.sessionFiles());
    try std.testing.expectEqualStrings(wrong_bytes, try ctx.read(wrong.path));
    try std.testing.expectEqualStrings(exact_bytes, try ctx.read(exact.path));

    for ([_]struct { selector: []const u8, archive: Seed }{
        .{ .selector = "kept-prefix", .archive = matching },
        .{ .selector = literal.path, .archive = literal },
    }) |keep| {
        const continued = try ctx.pi(&.{
            "--session", keep.selector, "--no-tools", "--no-mcp", "--no-approve", "-p", next,
        }, .{});
        try std.testing.expectEqualStrings(answer ++ "\n", continued.stdout);
        try Case.expectStringList(&.{ keep.archive.prior, next }, try ctx.userMessages(keep.archive.path));
    }
    const memory_only = try ctx.pi(&.{
        "--session", "resume-key", "--no-session", "--no-tools", "--no-mcp", "--no-approve", "-p", next,
    }, .{});
    try std.testing.expectEqualStrings(answer ++ "\n", memory_only.stdout);
    try Case.expectStringList(before, try ctx.sessionFiles());
    try std.testing.expectEqualStrings(wrong_bytes, try ctx.read(wrong.path));
    try std.testing.expectEqualStrings(exact_bytes, try ctx.read(exact.path));
}

fn exactIds(ctx: *Case) !void {
    const names = [_][]const u8{ "Review-1.0", "Review", "review", "CON", "label.jsonl" };
    for (names) |name| {
        _ = try ctx.pi(&.{ "--session-id", name, "-p", try std.fmt.allocPrint(ctx.a, "first-{s}", .{name}) }, .{});
    }
    try std.testing.expectEqual(names.len, (try ctx.sessionFiles()).len);
    for (names) |name| _ = try lookupSession(ctx, name);
    try std.testing.expect(!(try ctx.exists("label.jsonl")));
    const review = try lookupSession(ctx, "Review");
    _ = try ctx.pi(&.{ "--session-id", "Review", "-p", "new-turn" }, .{});
    const before = try ctx.read(review);
    try Case.contains(before, "new-turn");
    for ([_][]const u8{ "Review-1.0", "review" }) |name|
        try Case.absent(try ctx.read(try lookupSession(ctx, name)), "new-turn");
    _ = try ctx.pi(&.{ "--session-id", "Branch.A", "--fork", "Review", "-p", "fork-turn" }, .{});
    const branch = try ctx.read(try lookupSession(ctx, "Branch.A"));
    try Case.contains(branch, "new-turn");
    try Case.contains(branch, "fork-turn");
    const taken = try ctx.pi(&.{ "--session-id", "Review", "--fork", "review", "-p", "should-fail" }, .{ .success = false });
    try Case.contains(taken.stderr, "SessionIdTaken");

    const rpc = try ctx.rpc("{\"type\":\"get_state\"}\n{\"type\":\"get_messages\"}\n", &.{ "--no-session", "--session-id", "Review" });
    try std.testing.expectEqual(@as(usize, 2), rpc.len);
    const state = try Case.data(rpc[0]);
    try std.testing.expectEqualStrings("Review", try Case.text(state, "sessionId"));
    try std.testing.expectEqual(@as(usize, 0), try Case.count(try Case.data(rpc[1]), "messages"));
    try std.testing.expect(!state.object.contains("sessionFile"));
    try std.testing.expectEqualStrings(before, try ctx.read(review));
    try ctx.write("sessions/duplicate.jsonl", before);
    const ambiguous = try ctx.pi(&.{ "--session-id", "Review", "-p", "skip" }, .{ .success = false });
    try Case.contains(ambiguous.stderr, "AmbiguousSession");
}

fn bareForkBasenameIdentity(ctx: *Case) !void {
    const wrong_path = "sessions/source-key.jsonl";
    const exact_path = "sessions/correct-header.jsonl";
    const matching_path = "sessions/kept-prefix.jsonl";
    const wrong =
        \\{"type":"header","id":"unrelated-id","cwd":"."}
        \\{"type":"message","id":"u","parentId":null,"role":"user","content":"literal file contents"}
        \\
    ;
    const exact =
        \\{"type":"header","id":"source-key","cwd":"."}
        \\{"type":"message","id":"u","parentId":null,"role":"user","content":"exact neighbor contents"}
        \\
    ;
    const matching =
        \\{"type":"header","id":"kept-prefix-longer","cwd":"."}
        \\{"type":"message","id":"u","parentId":null,"role":"user","content":"matching prefix contents"}
        \\
    ;
    try ctx.write(wrong_path, wrong);
    try ctx.write(exact_path, exact);
    try ctx.write(matching_path, matching);
    try ctx.answers(&.{});

    const before = try ctx.sessionFiles();
    try std.testing.expectEqual(@as(usize, 3), before.len);
    const refused = try ctx.pi(&.{
        "--fork", "source-key", "--no-tools", "--no-mcp", "--no-approve", "-i",
    }, .{ .input = "/quit\n", .success = false });
    try Case.contains(refused.stderr, "SessionChanged");
    try std.testing.expectEqualStrings("", refused.stdout);
    try Case.expectStringList(before, try ctx.sessionFiles());
    try std.testing.expectEqualStrings(wrong, try ctx.read(wrong_path));
    try std.testing.expectEqualStrings(exact, try ctx.read(exact_path));
    try std.testing.expectEqualStrings(matching, try ctx.read(matching_path));

    for ([_]struct { selector: []const u8, expected: []const u8 }{
        .{ .selector = "kept-prefix", .expected = "matching prefix contents" },
        .{ .selector = wrong_path, .expected = "literal file contents" },
    }) |keep| {
        const existing = try ctx.sessionFiles();
        _ = try ctx.pi(&.{
            "--fork", keep.selector, "--no-tools", "--no-mcp", "--no-approve", "-i",
        }, .{ .input = "/quit\n" });
        const after = try ctx.sessionFiles();
        try std.testing.expectEqual(existing.len + 1, after.len);
        const child = found: for (after) |path| {
            for (existing) |old| {
                if (Case.eql(path, old)) continue :found;
            }
            break :found path;
        } else return error.MissingFixtureSession;
        try Case.expectStringList(&.{keep.expected}, try ctx.userMessages(child));
    }
    try std.testing.expectEqualStrings(wrong, try ctx.read(wrong_path));
    try std.testing.expectEqualStrings(exact, try ctx.read(exact_path));
    try std.testing.expectEqualStrings(matching, try ctx.read(matching_path));
}
