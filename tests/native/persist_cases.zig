//! Persistence, archive imports, profile precedence and typed RPC recovery.
const std = @import("std");
const Case = @import("case.zig");
const Live = @import("live.zig");
const Json = Case.Json;
const Io = std.Io;
const expect = std.testing.expect;
const eql = std.testing.expectEqualStrings;
const text = Case.text;
const field = Case.field;
const at = Case.at;
const has = Case.contains;
const not = Case.absent;
const truth = Case.truth;
const num = Case.number;

pub const cases = .{
    .{ "test_session_directory_settings_and_override_priority", directories },
    .{ "test_shared_session_store_never_auto_selects_another_working_directory", shared },
    .{ "test_cli_plain_resume_selects_exact_id_when_a_longer_id_shares_its_prefix", plainResumeFullId },
    .{ "test_auto_save_continue_and_fork_across_processes", continueFork },
    .{ "test_cli_continue_without_saved_session_defers_title_until_conversation", deferGeneratedContinueTitle },
    .{ "test_native_backup_restores_all_branches_and_exact_id_without_clobbering", backup },
    .{ "test_foreign_import_preserves_id_but_never_adopts_execution_directory", foreign },
    .{ "test_tree_new_resume_and_clone", cloneTree },
    .{ "test_session_clone_active_repl_does_not_duplicate_inactive_siblings", cloneActive },
    .{ "test_session_parent_is_metadata_not_an_open_or_share_instruction", parentMeta },
    .{ "test_rpc_trimmed_session_titles_and_visible_assistant_text_are_non_destructive", trimmedNames },
    .{ "test_bare_name_reads_only_a_valid_current_title", bareCurrentName },
    .{ "test_cli_same_literal_title_keeps_clean_native_archive_bytes", repeatLiteralLaunchTitle },
    .{ "test_cli_text_session_name_validates_literal_before_provider", validateLaunchTitle },
    .{ "test_cli_plain_saved_listing_refuses_name_and_keeps_archive_unchanged", plainListingRejectsName },
    .{ "test_cli_generated_title_persists_only_with_conversation", deferGeneratedTitle },
    .{ "test_cli_confirmed_plain_resume_refuses_blank_launch_title_without_writes", confirmedPlainResumeLaunchTitle },
    .{ "test_cli_titled_bare_session_requires_existing_unique_selection", titledBareSessionSelector },
    .{ "test_cli_titled_bare_session_refuses_unrelated_native_id_at_fast_path", titledBareFastPathIdentity },
    .{ "test_cli_titled_bare_session_uses_stored_ids_before_filename_shortcuts", titledBareStoredIdentity },
    .{ "test_plain_name_requires_complete_unambiguous_line_only_for_mutation", plainNameSubmissionFraming },
    .{ "test_rpc_last_assistant_text_distinguishes_blank_stop_from_blank_length", blankAssistantFinishWire },
    .{ "test_rpc_closeout_last_assistant_text_from_admitted_blocks", lastAssistantProjection },
    .{ "test_rpc_current_turn_assistant_text_requires_a_visible_completed_answer", currentTurnAssistantProjection },
    .{ "test_rpc_conversation_view_preserves_only_supported_visible_active_messages", conversationMessageView },
    .{ "test_rpc_active_recorded_usage_is_selected_and_keeps_unavailable_distinct", activeRecordedUsageStats },
    .{ "test_rpc_original_active_usage_keeps_selected_receipts_and_unknowns_distinct", originalActiveReceiptStats },
    .{ "test_rpc_closeout_session_title_line_break_normalization", normalizedTitles },
    .{ "test_rpc_same_effective_title_keeps_clean_native_archive_bytes", sameEffectiveRpcTitle },
    .{ "test_rpc_opt_in_session_info_reports_effective_titles_without_extra_frames", sessionStateEvents },
    .{ "test_rpc_ordinary_bare_switch_checks_resolved_identity_before_replacing_owner", rpcBareSwitchIdentity },
    .{ "test_rpc_no_save_switch_validates_exact_target_and_retains_stale_source", guardedExactSwitch },
    .{ "test_rpc_generated_setup_defers_title_and_parent_until_conversation", generatedRpcMetadata },
    .{ "test_rpc_new_session_empty_parent_matches_omission_without_bypassing_dirty_source_safeguards", emptyRpcGeneratedParent },
    .{ "test_rpc_session_lifecycle_updates_title_only_after_successful_change", lifecycleTitles },
    .{ "test_typed_rpc_sessions_are_persistent_and_fork_before_selection", typed },
    .{ "test_rpc_clone_expected_source_refuses_changed_selection_and_stale_bytes", guardedClone },
    .{ "test_rpc_fork_active_visible_scope_refuses_without_replacing", activeVisibleFork },
    .{ "test_rpc_fork_target_pages_preserve_eligibility_and_reject_stale_selection", pagedVisibleForkTargets },
    .{ "test_rpc_visible_stored_fork_messages_preserves_append_order_and_bounds", visibleStoredForkView },
    .{ "test_rpc_pi_fork_messages_preserve_only_authored_text", piForkMediaText },
    .{ "test_rpc_pi_fork_reply_uses_only_authored_selected_user_text", piForkReplyMediaText },
    .{ "test_rpc_guarded_entry_pages_reject_moved_or_replaced_selection", stableEntryPages },
    .{ "test_rpc_tree_neighborhood_keeps_exact_stored_edges_without_payloads", treeNeighborhoodEdges },
    .{ "test_rpc_compaction_preview_matches_local_cut_without_mutation", rpcCompactionPreview },
    .{ "test_local_export_literal_paths_and_distinct_safe_defaults", localExportPaths },
    .{ "test_session_fork_project_native_copy_uses_current_directory", forkProject },
    .{ "test_session_fork_project_foreign_copy_remains_read_only_at_source", forkForeignProject },
    .{ "test_session_fork_project_exact_id_does_not_cross_projects", exactProjectIdentity },
    .{ "test_typed_rpc_recovery_no_silent_success", recover },
    .{ "test_rpc_first_rejected_input_leaves_no_session_file", firstRejected },
};

fn user(ctx: *Case, p: []const u8, value: []const u8) !void {
    const rows = try ctx.jsonLines(try ctx.read(p));
    try expect(rows.len > 1);
    try eql(value, try text(rows[1], "content"));
}

fn oldTime(ctx: *Case, p: []const u8) !void {
    try ctx.setSeconds(p, 1_600_000_000);
}

fn sessionNames(ctx: *Case, directory: []const u8) ![]const []const u8 {
    const opened = try ctx.dir.openDir(ctx.io, directory, .{ .iterate = true });
    defer opened.close(ctx.io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = opened.iterate();
    while (try it.next(ctx.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".jsonl")) continue;
        try names.append(ctx.a, try std.fs.path.join(ctx.a, &.{ directory, entry.name }));
    }
    return names.items;
}

fn sole(ctx: *Case, folder: []const u8) ![]const u8 {
    const names = try sessionNames(ctx, folder);
    try expect(names.len == 1);
    return names[0];
}

fn onlyOther(names: []const []const u8, excluded: []const []const u8) ![]const u8 {
    var other: ?[]const u8 = null;
    for (names) |name| {
        var match = false;
        for (excluded) |prior| match = match or Case.eql(name, prior);
        if (match) continue;
        try expect(other == null);
        other = name;
    }
    return other orelse error.NoAdditionalFixture;
}

fn directories(ctx: *Case) !void {
    try expect(ctx.env.orderedRemove("PI_SESSION_DIR"));
    try ctx.write("agent/settings.json", "{\"sessionDir\":\"~/my-sessions\"}");
    _ = try ctx.pi(&.{ "-p", "settings" }, .{});
    try user(ctx, try sole(ctx, "my-sessions"), "settings");
    try ctx.env.put("PI_SESSION_DIR", try ctx.path("env"));
    _ = try ctx.pi(&.{ "-p", "environment" }, .{});
    _ = try ctx.pi(&.{ "--session-dir", try ctx.path("flags"), "-p", "flags" }, .{});
    try user(ctx, try sole(ctx, "env"), "environment");
    try user(ctx, try sole(ctx, "flags"), "flags");
    for ([_][2][]const u8{ .{ "--resume", "-p" }, .{ "--resume", "--continue" }, .{ "--list-sessions", "hello" } }) |item|
        _ = try ctx.pi(&item, .{ .success = false });
}

fn shared(ctx: *Case) !void {
    try ctx.makeDir("project");
    try ctx.makeDir("project-2");
    _ = try ctx.pi(&.{ "--session-id", "elsewhere", "--name", "not-a-choice", "-p", "unrelated" }, .{ .cwd = "project-2" });
    const other = try sole(ctx, "sessions");
    const before = try ctx.read(other);
    _ = try ctx.pi(&.{ "--continue", "--export", "none.html" }, .{ .cwd = "project", .mock = false, .success = false });
    try expect(!(try ctx.exists("project/none.html")));
    try ctx.answersValue(.{.{ .content = "local-only", .expect = .{ .message_count = 2 } }});
    _ = try ctx.pi(&.{ "--continue", "-p", "here" }, .{ .cwd = "project" });
    const local = try onlyOther(try ctx.sessionFiles(), &.{other});
    try oldTime(ctx, local);
    const listing = try ctx.pi(&.{ "--list-sessions", "--mode", "json" }, .{ .cwd = "project", .mock = false });
    try eql(try ctx.path(local), try text(try ctx.parse(listing.stdout), "path"));
    try not((try ctx.pi(&.{"--resume"}, .{ .cwd = "project", .mock = false })).stdout, "not-a-choice");
    try not((try ctx.pi(&.{"-i"}, .{ .cwd = "project", .input = "/resume\n/quit\n" })).stdout, "not-a-choice");
    _ = try ctx.pi(&.{ "--continue", "--export", "recent.jsonl" }, .{ .cwd = "project", .mock = false });
    const recent = try ctx.read("project/recent.jsonl");
    try has(recent, "local-only");
    try not(recent, "unrelated");
    try ctx.answersValue(.{.{ .content = "updated", .expect = .{ .message_count = 4 } }});
    _ = try ctx.pi(&.{ "--continue", "-p", "again" }, .{ .cwd = "project" });
    const rows = try ctx.jsonLines(try ctx.read(local));
    try expect(rows.len > 0);
    try eql("updated", try text(rows[rows.len - 1], "content"));
    try eql(before, try ctx.read(other));
    _ = try ctx.pi(&.{ "--export", try ctx.path(other), "explicit.jsonl" }, .{ .cwd = "project", .mock = false });
    try has(try ctx.read("project/explicit.jsonl"), "unrelated");
}

fn plainResumeFullId(ctx: *Case) !void {
    const exact_file = "sessions/plain-resume-ref.jsonl";
    const longer_file = "sessions/plain-resume-ref-next.jsonl";
    const cwd = try std.json.Stringify.valueAlloc(ctx.a, ctx.root, .{});
    const exact_archive = try std.mem.concat(ctx.a, u8, &.{
        "{\"type\":\"header\",\"id\":\"ref\",\"cwd\":",
        cwd,
        ",\"name\":\"Shared resume title\",\"tipId\":\"ref-original\",\"next_seq\":2}\n",
        "{\"type\":\"message\",\"id\":\"ref-original\",\"parentId\":null,\"role\":\"user\",\"content\":\"fictional exact original\"}\n",
    });
    const longer_archive = try std.mem.concat(ctx.a, u8, &.{
        "{\"type\":\"header\",\"id\":\"ref-next\",\"cwd\":",
        cwd,
        ",\"name\":\"Shared resume title\",\"tipId\":\"next-original\",\"next_seq\":2}\n",
        "{\"type\":\"message\",\"id\":\"next-original\",\"parentId\":null,\"role\":\"user\",\"content\":\"fictional longer original\"}\n",
    });
    try ctx.write(exact_file, exact_archive);
    try ctx.write(longer_file, longer_archive);
    try expect((try ctx.sessionFiles()).len == 2);
    try ctx.answers(&.{});

    const result = try ctx.pi(&.{ "--resume", "-i", "--no-tools", "--no-mcp", "--no-approve" }, .{
        .input = "ref\n/session\n/quit\n",
    });
    const prompt = "Resume number or ID (blank cancels)> ";
    const prompt_at = std.mem.indexOf(u8, result.stdout, prompt) orelse return error.ExpectedLine;
    const listing = result.stdout[0..prompt_at];
    try has(listing, ". ref  Shared resume title  ");
    try has(listing, ". ref-next  Shared resume title  ");
    const after_selection = result.stdout[prompt_at + prompt.len ..];
    try has(after_selection, "session id=ref name=Shared resume title messages=1 tip=ref-original\n");
    try not(after_selection, "session id=ref-next ");
    try not(after_selection, "Ambiguous ID. Choose a number.");
    try not(after_selection, "No matching session.");
    try not(after_selection, prompt);
    try eql("", result.stderr);
    try expect((try ctx.sessionFiles()).len == 2);
    try eql(exact_archive, try ctx.read(exact_file));
    try eql(longer_archive, try ctx.read(longer_file));
}

fn continueFork(ctx: *Case) !void {
    _ = try ctx.pi(&.{ "--continue", "-p", "first" }, .{});
    const original = try sole(ctx, "sessions");
    const initial = try ctx.read(original);
    _ = try ctx.pi(&.{ "-p", "second" }, .{});
    const second = try onlyOther(try ctx.sessionFiles(), &.{original});
    try oldTime(ctx, original);
    _ = try ctx.pi(&.{ "--continue", "-p", "follow up" }, .{});
    try eql(initial, try ctx.read(original));
    const continued = try ctx.jsonLines(try ctx.read(second));
    var turns: std.ArrayList([]const u8) = .empty;
    for (continued, 0..) |row, i| if (i % 2 == 1) try turns.append(ctx.a, try text(row, "content"));
    try Case.expectStringList(&.{ "second", "follow up" }, turns.items);
    const stem = std.fs.path.stem(original);
    try expect(stem.len >= 12);
    _ = try ctx.pi(&.{ "--fork", stem[0..12], "-p", "child" }, .{});
    const child = try onlyOther(try ctx.sessionFiles(), &.{ original, second });
    try eql(initial, try ctx.read(original));
    const start = try ctx.jsonLines(initial);
    const result = try ctx.jsonLines(try ctx.read(child));
    try expect(start.len > 0 and result.len > 1);
    try expect(!Case.eql(try text(start[0], "id"), try text(result[0], "id")));
    try eql("child", try text(result[result.len - 2], "content"));
}

fn deferGeneratedContinueTitle(ctx: *Case) !void {
    const requested_title = "\u{3000}  fictional\r\n\rcontinue  title \u{03a9}\t ";
    const title = "fictional continue  title \u{03a9}";
    const question = "fictional first question after continue";
    const reply = "fictional first reply after continue";
    try expect((try ctx.sessionFiles()).len == 0);
    try ctx.answers(&.{});

    const empty = try ctx.pi(&.{ "-i", "--continue", "--no-tools", "--no-mcp", "--no-approve", "-n", requested_title }, .{
        .input = "/name\n/quit\n",
    });
    try has(empty.stdout, "Session name: " ++ title);
    try eql("", empty.stderr);
    try expect((try ctx.sessionFiles()).len == 0);

    try ctx.answers(&.{reply});
    const first = try ctx.pi(&.{ "-i", "--continue", "--no-tools", "--no-mcp", "--no-approve", "--name", requested_title }, .{
        .input = question ++ "\n/quit\n",
    });
    try has(first.stdout, reply);
    try eql("", first.stderr);
    const path = try sole(ctx, "sessions");
    const saved = try ctx.read(path);
    const rows = try ctx.jsonLines(saved);
    try expect(rows.len == 3);
    const id = try text(rows[0], "id");
    const tip = try text(rows[2], "id");
    try eql(std.fs.path.stem(path), id);
    try eql(title, try text(rows[0], "name"));
    try eql(tip, try text(rows[0], "tipId"));
    try eql("user", try text(rows[1], "role"));
    try eql(question, try text(rows[1], "content"));
    try eql("assistant", try text(rows[2], "role"));
    try eql(reply, try text(rows[2], "content"));

    try ctx.answers(&.{});
    const selected = try ctx.pi(&.{ "-i", "--continue", "--no-tools", "--no-mcp", "--no-approve", "-n", requested_title }, .{
        .input = "/session\n/quit\n",
    });
    const status = try std.fmt.allocPrint(ctx.a, "session id={s} name={s} messages=2 tip={s}\n", .{ id, title, tip });
    try has(selected.stdout, status);
    try eql("", selected.stderr);
    try eql(path, try sole(ctx, "sessions"));
    try eql(saved, try ctx.read(path));
}

fn forkProject(ctx: *Case) !void {
    try ctx.makeDir("source-project");
    try ctx.makeDir("current-project");
    _ = try ctx.pi(&.{ "-i", "--session-id", "original" }, .{
        .cwd = "source-project",
        .input = "root question\nselected branch\n/label m3 keeps-label\n/tree m2\nother branch\n/tree m4\n/quit\n",
    });
    const source = try sole(ctx, "sessions");
    const source_path = try ctx.path(source);
    const bytes = try ctx.read(source);
    const before = try ctx.jsonLines(bytes);
    try expect(before.len == 7);
    try eql(try ctx.path("source-project"), try text(before[0], "cwd"));
    try eql("m4", try text(before[0], "tipId"));

    try ctx.answersValue(.{.{ .content = "new project output", .expect = .{ .message_count = 6 } }});
    _ = try ctx.pi(&.{ "--fork", source_path, "--session-id", "local-copy", "-p", "new project turn" }, .{ .cwd = "current-project" });
    const fork = try onlyOther(try ctx.sessionFiles(), &.{source});
    const after = try ctx.jsonLines(try ctx.read(fork));
    try expect(after.len == before.len + 2);
    try eql("local-copy", try text(after[0], "id"));
    try eql(try ctx.path("current-project"), try text(after[0], "cwd"));
    try eql(source_path, try text(after[0], "parentSession"));
    try eql("m8", try text(after[0], "tipId"));
    try equalRows(before[1..], after[1..before.len]);
    try eql("m4", try text(after[before.len], "parentId"));
    try eql("new project turn", try text(after[before.len], "content"));
    try eql("new project output", try text(after[before.len + 1], "content"));

    const listing = try ctx.pi(&.{ "--list-sessions", "--mode", "json" }, .{ .cwd = "current-project", .mock = false });
    const rows = try ctx.jsonLines(listing.stdout);
    try expect(rows.len == 1);
    try eql("local-copy", try text(rows[0], "id"));
    _ = try ctx.pi(&.{ "--continue", "--export", "latest.jsonl" }, .{ .cwd = "current-project", .mock = false });
    const exported = try ctx.read("current-project/latest.jsonl");
    try has(exported, "selected branch");
    try has(exported, "new project output");
    try not(exported, "other branch");
    try not(exported, "parentSession");

    _ = try ctx.pi(&.{ "--fork", source_path, "--session-leaf", "m6", "--session-id", "local-leaf", "-p", "picked leaf" }, .{ .cwd = "current-project" });
    const slice = try onlyOther(try ctx.sessionFiles(), &.{ source, fork });
    const selected = try ctx.jsonLines(try ctx.read(slice));
    try expect(selected.len == 7);
    try eql(try ctx.path("current-project"), try text(selected[0], "cwd"));
    try eql(source_path, try text(selected[0], "parentSession"));
    try equalRows(before[1..3], selected[1..3]);
    try equalRows(before[5..7], selected[3..5]);
    try eql("m6", try text(selected[5], "parentId"));
    try eql(bytes, try ctx.read(source));
}

fn forkForeignProject(ctx: *Case) !void {
    const archive = "foreign.jsonl";
    const source =
        \\{"type":"session","version":3,"cwd":"unavailable-archived-location","id":"upstream-id","timestamp":"2026-05-01T00:00:00.000Z"}
        \\{"type":"message","id":"a1","parentId":null,"timestamp":"2026-05-01T00:00:01.000Z","message":{"role":"user","content":"preserved original text"}}
        \\
    ;
    try ctx.write(archive, source);
    try ctx.makeDir("launch-project");
    const path = try ctx.path(archive);
    _ = try ctx.pi(&.{ "--fork", path, "--session-id", "from-upstream", "--read-only", "-p", "continuation" }, .{ .cwd = "launch-project" });
    const copy = try sole(ctx, "sessions");
    const rows = try ctx.jsonLines(try ctx.read(copy));
    try expect(rows.len >= 4);
    try eql("from-upstream", try text(rows[0], "id"));
    try eql(try ctx.path("launch-project"), try text(rows[0], "cwd"));
    try eql(path, try text(rows[0], "parentSession"));
    try eql("a1", try text(rows[1], "id"));
    try eql("preserved original text", try text(rows[1], "content"));
    try eql("a1", try text(rows[2], "parentId"));
    const listing = try ctx.pi(&.{ "--list-sessions", "--mode", "json" }, .{ .cwd = "launch-project", .mock = false });
    try eql("from-upstream", try text(try ctx.parse(listing.stdout), "id"));
    try eql(source, try ctx.read(archive));
    try expect(!(try ctx.exists("unavailable-archived-location")));
}

fn exactProjectIdentity(ctx: *Case) !void {
    try ctx.makeDir("one");
    try ctx.makeDir("two");
    _ = try ctx.pi(&.{ "--session-id", "project-key", "-p", "original turn" }, .{ .cwd = "one" });
    const path = try sole(ctx, "sessions");
    const before = try ctx.read(path);
    const conflict = try ctx.pi(&.{ "--session-id", "project-key", "-p", "not opened" }, .{ .cwd = "two", .success = false });
    try has(conflict.stderr, "SessionProjectMismatch");
    try eql("", conflict.stdout);
    try eql(path, try sole(ctx, "sessions"));
    try eql(before, try ctx.read(path));

    _ = try ctx.pi(&.{ "--session-id", "project-key", "-p", "original project's follow-up" }, .{ .cwd = "one" });
    const owned = try ctx.read(path);
    const rows = try ctx.jsonLines(owned);
    try expect(rows.len == 5);
    try eql("project-key", try text(rows[0], "id"));
    try eql("original project's follow-up", try text(rows[3], "content"));
    _ = try ctx.pi(&.{ "--session-id", "project-key", "--session-dir", try ctx.path("separate"), "-p", "independent turn" }, .{ .cwd = "two" });
    try user(ctx, try sole(ctx, "separate"), "independent turn");
    try eql(owned, try ctx.read(path));
}

fn equalRows(a: []const Json, b: []const Json) !void {
    try expect(a.len == b.len);
    for (a, b) |left, right| try expect(Case.jsonEqual(left, right));
}

fn backup(ctx: *Case) !void {
    const name = "all branches.jsonl";
    _ = try ctx.pi(&.{ "-i", "--session-id", "original", "--name", "restore this" }, .{
        .input = "first\nsecond\n/label m3 sibling\n/tree m2\nalternative\n/backup all branches.jsonl\n/export active.jsonl\n/quit\n",
    });
    const before = try ctx.read(name);
    const rows = try ctx.jsonLines(before);
    try expect(rows.len == 7);
    try eql("m6", try text(rows[0], "tipId"));
    try eql("sibling", try text(rows[3], "piZigLabel"));
    try eql("m2", try text(rows[5], "parentId"));
    try not(try ctx.read("active.jsonl"), "second");
    const receipt = try ctx.pi(&.{ "-i", "--session-dir", "restored", "--read-only" }, .{
        .input = "/import all branches.jsonl\n/session\n/tree m4\n/labels\n/backup all branches.jsonl\n/import all branches.jsonl\n/quit\n",
    });
    for ([_][]const u8{ "id=original name=restore this", "sibling", "Session ID unavailable" }) |marker| try has(receipt.stdout, marker);
    try eql(before, try ctx.read(name));
    const dest = try sole(ctx, "restored");
    const copied = try ctx.jsonLines(try ctx.read(dest));
    try expect(copied.len == rows.len);
    var expected_head = try ctx.parse(try std.json.Stringify.valueAlloc(ctx.a, rows[0], .{}));
    try expect(expected_head == .object);
    try expected_head.object.put(ctx.a, "tipId", .{ .string = "m4" });
    try expect(Case.jsonEqual(expected_head, copied[0]));
    try equalRows(rows[1..], copied[1..]);
    _ = try ctx.pi(&.{ "-i", "--session-dir", "restored", "--session-id", "original" }, .{ .input = "/import-copy all branches.jsonl\n/quit\n" });
    const paths = try sessionNames(ctx, "restored");
    try expect(paths.len == 2);
    const twin = try ctx.jsonLines(try ctx.read(try onlyOther(paths, &.{dest})));
    try expect(twin.len > 0 and !Case.eql("original", try text(twin[0], "id")));
    try equalRows(rows[1..], twin[1..]);
    try eql(before, try ctx.read(name));
}

fn foreign(ctx: *Case) !void {
    const first = "{\"type\":\"session\",\"version\":3,\"cwd\":\"unavailable\",\"id\":";
    const rest = "}\n{\"type\":\"message\",\"id\":\"turn\",\"parentId\":null,\"message\":{\"role\":\"user\",\"content\":\"untrusted-history\"}}";
    const archive = "upstream.jsonl";
    const source = first ++ "\"id-1\"" ++ rest;
    try ctx.write(archive, source);
    try ctx.write("sample.txt", "trusted root");
    try ctx.answersValue(.{ .{ .tool_calls = .{.{ .id = "t", .name = "read", .arguments = .{ .path = "sample.txt" } }} }, .{ .content = "ok" } });
    const output = try ctx.pi(&.{ "-i", "--read-only" }, .{ .input = "/import upstream.jsonl\ncheck\n/quit\n" });
    try has(output.stdout, "Working directory, tool permissions and model unchanged");
    const dest = try sole(ctx, "sessions");
    const result = try ctx.jsonLines(try ctx.read(dest));
    try expect(result.len > 1);
    try eql("id-1", try text(result[0], "id"));
    try eql("unavailable", try text(result[0], "cwd"));
    try has(try text(result[result.len - 2], "content"), "trusted root");
    try eql(source, try ctx.read(archive));
    try ctx.write(archive, first ++ "\"../rejected\"" ++ rest);
    const rejects = try ctx.pi(&.{ "-i", "--no-session" }, .{ .input = "/import upstream.jsonl\n/quit\n" });
    try has(rejects.stdout, "Session ID unavailable");
    try eql(dest, try sole(ctx, "sessions"));
}

fn cloneTree(ctx: *Case) !void {
    _ = try ctx.pi(&.{ "--interactive", "--session", "source.jsonl" }, .{
        .input = "first\nsecond\n/tree m2\n/fork\nthird\n/new\nfourth\n/resume source.jsonl\n/clone --all-branches\n/name copy\n/quit\n",
    });
    const source = try ctx.jsonLines(try ctx.read("source.jsonl"));
    try expect(source.len == 5);
    try eql("m2", try text(source[0], "tipId"));
    const names = try ctx.sessionFiles();
    try expect(names.len == 3);
    var observed: [3][]const u8 = undefined;
    var copies: usize = 0;
    for (names, &observed) |name, *value| {
        const rows = try ctx.jsonLines(try ctx.read(name));
        try expect(rows.len > 1);
        if (Case.eql("copy", try text(rows[0], "name"))) {
            copies += 1;
            try equalRows(source[1..], rows[1..]);
        }
        value.* = try text(rows[rows.len - 2], "content");
    }
    try expect(copies == 1);
    std.mem.sort([]const u8, &observed, {}, struct {
        fn less(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.order(u8, left, right) == .lt;
        }
    }.less);
    try Case.expectStringList(&.{ "fourth", "second", "third" }, &observed);
}

fn cloneActive(ctx: *Case) !void {
    const source = "active-source.jsonl";
    _ = try ctx.pi(&.{ "-i", "--session", source }, .{
        .input = "root turn\nold sibling\n/label m3 old-label\n/tree m2\nchosen branch\n/label m5 retained-label\n/quit\n",
    });
    const source_bytes = try ctx.read(source);
    const original = try ctx.jsonLines(source_bytes);
    try expect(original.len == 7);
    const source_path = try ctx.path(source);
    const copied = try ctx.pi(&.{ "-i", "--session", source_path }, .{
        .input = "/clone --unknown\n/clone\n/labels\n/quit\n",
    });
    try has(copied.stdout, "Usage: /clone [--all-branches]");
    try has(copied.stdout, "Session cloned.");
    try has(copied.stdout, "retained-label");
    try not(copied.stdout, "old-label");
    const path = try sole(ctx, "sessions");
    const copy = try ctx.jsonLines(try ctx.read(path));
    try expect(copy.len == 5);
    try expect(!Case.eql(try text(original[0], "id"), try text(copy[0], "id")));
    try eql(source_path, try text(copy[0], "parentSession"));
    try eql("m6", try text(copy[0], "tipId"));
    try equalRows(original[1..3], copy[1..3]);
    try equalRows(original[5..7], copy[3..5]);
    try eql(source_bytes, try ctx.read(source));

    const empty = try ctx.pi(&.{ "-i", "--no-session" }, .{ .input = "/clone\n/session\n/quit\n" });
    try has(empty.stdout, "No active branch to clone.");
    try not(empty.stdout, "Session cloned.");
    try eql(path, try sole(ctx, "sessions"));
}

fn responses(ctx: *Case, messages: []const u8, flags: []const []const u8, count: usize) ![]const Json {
    const replies = try ctx.pick(try ctx.rpc(messages, flags), "type", "response");
    try std.testing.expectEqual(count, replies.len);
    return replies;
}

fn parentMeta(ctx: *Case) !void {
    const parent = try ctx.path("never-open-this.jsonl");
    const first = try std.json.Stringify.valueAlloc(ctx.a, .{ .type = "new_session", .parentSession = parent }, .{});
    const rest =
        \\
        \\{"type":"get_state"}
        \\{"type":"prompt","message":"child"}
        \\{"type":"new_session","parentSession":"bad\u0000parent"}
        \\{"type":"get_state"}
        \\{"type":"export_jsonl","outputPath":"portable.jsonl"}
        \\{"type":"clone"}
        \\{"type":"get_state"}
        \\
    ;
    const input = try std.mem.concat(ctx.a, u8, &.{ first, rest });
    const reply = try responses(ctx, input, &.{}, 8);
    try expect(try truth(reply[0], "success"));
    const active = try Case.data(reply[1]);
    try eql(parent, try text(active, "parentSession"));
    try expect(!try truth(reply[3], "success"));
    try eql(try text(active, "sessionId"), try text(try Case.data(reply[4]), "sessionId"));
    const source = try text(active, "sessionFile");
    const dir_base = try ctx.path("sessions");
    try expect(std.mem.startsWith(u8, source, dir_base) and source.len > dir_base.len and std.fs.path.isSep(source[dir_base.len]));
    const lines = try ctx.jsonLines(try ctx.read(source[ctx.root.len + 1 ..]));
    try expect(lines.len > 0);
    try eql(parent, try text(lines[0], "parentSession"));
    try eql(source, try text(try Case.data(reply[7]), "parentSession"));
    try not(try ctx.read("portable.jsonl"), "never-open-this");
    try expect(!(try ctx.exists("never-open-this.jsonl")));
}

fn trimmedNames(ctx: *Case) !void {
    const spacing = "\u{feff}\u{2029}\u{2028}\u{3000}\u{00a0}\u{2002}\u{2009}";
    const inside = "inside\u{202f}text";
    const untampered = spacing ++ inside ++ spacing;
    try ctx.answers(&.{ untampered, spacing });
    var prefix: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ spacing ++ "A\u{2003}B" ++ spacing, spacing, "hidden\u{202e}control", "m" ** 257 }) |name| {
        const row = try std.json.Stringify.valueAlloc(ctx.a, .{ .type = "set_session_name", .name = name }, .{});
        try prefix.appendSlice(ctx.a, row);
        try prefix.append(ctx.a, '\n');
    }
    const rest =
        \\{"type":"get_state"}
        \\{"type":"prompt","message":"first"}
        \\{"type":"get_last_assistant_text"}
        \\{"type":"get_messages"}
        \\{"type":"prompt","message":"second"}
        \\{"type":"get_last_assistant_text"}
        \\
    ;
    try prefix.appendSlice(ctx.a, rest);
    const rows = try responses(ctx, prefix.items, &.{"--no-session"}, 10);
    try expect(try truth(rows[0], "success"));
    for (rows[1..4]) |wrong| {
        try expect(!try truth(wrong, "success"));
        try has(try text(wrong, "error"), "InvalidSessionName");
    }
    try eql("A\u{2003}B", try text(try Case.data(rows[4]), "sessionName"));
    try expect(try truth(rows[5], "success"));
    try eql(inside, try text(try Case.data(rows[6]), "text"));
    const messages = try field(try Case.data(rows[7]), "messages");
    try expect(messages == .array and messages.array.items.len > 0);
    const last = messages.array.items[messages.array.items.len - 1];
    try eql(untampered, try text(try at(try field(last, "content"), 0), "text"));
    try expect(try truth(rows[8], "success"));
    try expect(try field(try Case.data(rows[9]), "text") == .null);
}

fn expectLastAssistantProjection(ctx: *Case, archive: []const u8, original: []const u8, answer: []const u8) !void {
    try ctx.write(archive, original);
    const replies = try ctx.rpc("{\"type\":\"get_last_assistant_text\",\"id\":\"last\"}\n", &.{
        "--no-session", "--session", archive, "--no-tools",
    });
    try expect(replies.len == 1);
    const expected = try std.fmt.allocPrint(ctx.a, "{{\"id\":\"last\",\"type\":\"response\",\"command\":\"get_last_assistant_text\",\"success\":true,\"data\":{{\"text\":{s}}}}}", .{answer});
    try ctx.expectJson(expected, replies[0]);
    try eql(original, try ctx.read(archive));
}

fn repeatLiteralLaunchTitle(ctx: *Case) !void {
    const archive = "literal-launch-title.jsonl";
    const cwd = try std.json.Stringify.valueAlloc(ctx.a, ctx.root, .{});
    const original = try std.mem.concat(ctx.a, u8, &.{
        "{ \"type\": \"header\", \"id\": \"literal-launch-title\", \"cwd\": ",
        cwd,
        ", \"name\": \"Exact title\", \"tipId\": \"active\", \"next_seq\": 5 }\r\n",
        "{ \"type\": \"message\", \"id\": \"root\", \"parentId\": null, \"role\": \"user\", \"content\": \"fictional local root\" }\r\n",
        "{ \"type\": \"message\", \"id\": \"active\", \"parentId\": \"root\", \"role\": \"assistant\", \"content\": \"fictional selected branch\" }\r\n",
        "{ \"type\": \"message\", \"id\": \"sibling\", \"parentId\": \"root\", \"role\": \"assistant\", \"content\": \"fictional retained sibling\" }\r\n",
    });
    try ctx.write(archive, original);
    try ctx.answers(&.{});
    for ([_][]const u8{ "--name", "-n" }) |flag| {
        _ = try ctx.pi(&.{ "-i", "--no-tools", "--no-mcp", "--session", archive, flag, "Exact title" }, .{ .input = "/quit\n" });
        try expect(std.mem.eql(u8, original, try ctx.read(archive)));
    }

    const equivalent = " \u{feff}Exact\r\n\rtitle\u{3000} ";
    _ = try ctx.pi(&.{ "-i", "--no-tools", "--no-mcp", "--session", archive, "-n", equivalent }, .{ .input = "/quit\n" });
    try eql(original, try ctx.read(archive));

    _ = try ctx.pi(&.{ "-i", "--no-tools", "--no-mcp", "--session", archive, "-n", "Changed title" }, .{ .input = "/quit\n" });
    const changed = try ctx.read(archive);
    try expect(!std.mem.eql(u8, original, changed));
    const rows = try ctx.jsonLines(changed);
    try expect(rows.len == 4);
    try eql("Changed title", try text(rows[0], "name"));
    try eql("literal-launch-title", try text(rows[0], "id"));
    try eql("active", try text(rows[0], "tipId"));
    try eql("root", try text(rows[1], "id"));
    try eql("fictional local root", try text(rows[1], "content"));
    try eql("active", try text(rows[2], "id"));
    try eql("root", try text(rows[2], "parentId"));
    try eql("fictional selected branch", try text(rows[2], "content"));
    try eql("sibling", try text(rows[3], "id"));
    try eql("root", try text(rows[3], "parentId"));
    try eql("fictional retained sibling", try text(rows[3], "content"));
}

fn bareCurrentName(ctx: *Case) !void {
    const cwd = try std.json.Stringify.valueAlloc(ctx.a, ctx.root, .{});
    const named = "  fictional local title  ";
    const scenarios = [_]struct { file: []const u8, title: []const u8, valid: bool }{
        .{ .file = "named-read.jsonl", .title = named, .valid = true },
        .{ .file = "unnamed-read.jsonl", .title = "", .valid = false },
        .{ .file = "unsafe-read.jsonl", .title = "fictional unsafe title\x1b[5m", .valid = false },
    };
    try ctx.answers(&.{});
    for (scenarios) |scenario| {
        const name = try std.json.Stringify.valueAlloc(ctx.a, scenario.title, .{});
        const original = try std.mem.concat(ctx.a, u8, &.{
            "{ \"type\": \"header\", \"id\": \"title-read\", \"cwd\": ", cwd,
            ", \"name\": ",                                              name,
            ", \"tipId\": \"root\", \"next_seq\": 2 }\r\n",              "{ \"type\": \"message\", \"id\": \"root\", \"parentId\": null, \"role\": \"user\", \"content\": \"fictional hidden-from-name output\" }\r\n",
        });
        try ctx.write(scenario.file, original);
        const got = try ctx.pi(&.{ "-i", "--no-tools", "--no-mcp", "--session", scenario.file }, .{ .input = "/name\n/quit\n" });
        if (scenario.valid) {
            try has(got.stdout, "Session name: " ++ named);
            try not(got.stdout, "usage: /name <session-name>");
        } else {
            try has(got.stdout, "usage: /name <session-name>");
            try not(got.stdout, "Session name: ");
        }
        try not(got.stdout, "fictional unsafe title");
        try not(got.stdout, "fictional hidden-from-name output");
        try eql(original, try ctx.read(scenario.file));
    }
}

fn validateLaunchTitle(ctx: *Case) !void {
    const bad_provider = "not-a-real-title-fixture-provider";
    for ([_][]const u8{ "--name", "-n" }) |flag| {
        for ([_][]const u8{ "", " \u{3000} ", "invalid\x1btitle", "\t\r\n\r \u{3000}\r\n", "unsafe\u{202e}title", "n" ** 257 }) |bad| {
            const result = try ctx.pi(&.{ "-i", "--no-tools", "--no-mcp", "--provider", bad_provider, flag, bad }, .{ .mock = false, .success = false });
            try has(result.stderr, "InvalidSessionName");
            try not(result.stderr, "UnknownProvider");
            try eql("", result.stdout);
        }
        const real_route = try ctx.pi(&.{ "-i", "--no-tools", "--no-mcp", "--provider", bad_provider, flag, "  fictional\r\n\rname  " }, .{ .mock = false, .success = false });
        try has(real_route.stderr, "UnknownProvider");
        try not(real_route.stderr, "InvalidSessionName");
    }
    try expect((try ctx.sessionFiles()).len == 0);
}

fn plainListingRejectsName(ctx: *Case) !void {
    const archive = "sessions/owned-list-title.jsonl";
    const profile = "agent/settings.json";
    const profile_bytes = "{ }\r\n";
    const title = "  fictional requested title  ";
    const cwd = try std.json.Stringify.valueAlloc(ctx.a, ctx.root, .{});
    const original = try std.mem.concat(ctx.a, u8, &.{
        "{\"type\":\"header\",\"id\":\"list-title-read\",\"cwd\":",
        cwd,
        ",\"name\":\"Recorded fictional title\",\"tipId\":\"read-root\",\"next_seq\":2}\n",
        "{\"type\":\"message\",\"id\":\"read-root\",\"parentId\":null,\"role\":\"user\",\"content\":\"fictional unlisted body\"}\n",
    });
    try ctx.write(archive, original);
    try ctx.write(profile, profile_bytes);
    const files = try ctx.sessionFiles();
    try expect(files.len == 1);

    const plain = try ctx.pi(&.{ "--list-sessions", "--offline", "--no-tools", "--no-mcp", "--no-approve" }, .{ .mock = false });
    try has(plain.stdout, "1. list-title-read  Recorded fictional title  ");
    try not(plain.stdout, "fictional unlisted body");
    try eql("", plain.stderr);

    const json = try ctx.pi(&.{ "--list-sessions", "--mode", "json", "--offline", "--no-tools", "--no-mcp", "--no-approve" }, .{ .mock = false });
    try eql("", json.stderr);
    const rows = try ctx.jsonLines(json.stdout);
    try expect(rows.len == 1);
    try eql("session", try text(rows[0], "type"));
    try eql("list-title-read", try text(rows[0], "id"));
    try eql("Recorded fictional title", try text(rows[0], "name"));
    try eql(try ctx.path(files[0]), try text(rows[0], "path"));
    try expect(!rows[0].object.contains("firstMessage"));
    try not(json.stdout, "fictional unlisted body");

    for ([_][]const []const u8{
        &.{ "--list-sessions", "--name", title, "--offline", "--no-tools", "--no-mcp", "--no-approve" },
        &.{ "-n", title, "--list-sessions", "--mode", "json", "--offline", "--no-tools", "--no-mcp", "--no-approve" },
    }) |args| {
        const denied = try ctx.pi(args, .{ .mock = false, .success = false });
        try expect(denied.term == .exited and denied.term.exited == 1);
        try eql("", denied.stdout);
        try eql("pi: ConflictingSessions\n", denied.stderr);
    }
    try Case.expectStringList(files, try ctx.sessionFiles());
    try eql(original, try ctx.read(archive));
    try eql(profile_bytes, try ctx.read(profile));
}

fn deferGeneratedTitle(ctx: *Case) !void {
    const requested_title = "  fictional" ++ ("\r\n" ** 130) ++ "launch  \u{03a9}  ";
    const title = "fictional launch  \u{03a9}";
    try ctx.answers(&.{});
    for ([_][]const u8{ "--name", "-n" }) |flag| {
        const seen = try ctx.pi(&.{ "-i", "--no-tools", "--no-mcp", flag, requested_title }, .{ .input = "/name\n/help\n/quit\n" });
        try has(seen.stdout, "Session name: " ++ title);
        try expect((try ctx.sessionFiles()).len == 0);
    }
    const local = try ctx.pi(&.{ "-i", "--no-tools", "--no-mcp" }, .{ .input = "/name fictional current title\n/name\n/quit\n" });
    try has(local.stdout, "Session named.");
    try has(local.stdout, "Session name: fictional current title");
    try expect((try ctx.sessionFiles()).len == 0);

    try ctx.answersValue(.{.{ .failure = "rate_limit" }});
    const rejected = try ctx.pi(&.{ "-i", "--no-tools", "--no-mcp", "--retries", "0", "-n", requested_title }, .{
        .input = "fictional rejected first question\n/name\n/quit\n",
    });
    try has(rejected.stdout, "Turn failed: ProviderRateLimited");
    try has(rejected.stdout, "Session name: " ++ title);
    try expect((try ctx.sessionFiles()).len == 0);

    try ctx.answers(&.{"fictional saved first reply"});
    _ = try ctx.pi(&.{ "-i", "--no-tools", "--no-mcp", "--name", requested_title }, .{ .input = "fictional saved first question\n/quit\n" });
    const path = try sole(ctx, "sessions");
    const before = try ctx.read(path);
    const rows = try ctx.jsonLines(before);
    try expect(rows.len == 3);
    const id = try text(rows[0], "id");
    try eql(std.fs.path.stem(path), id);
    try eql(title, try text(rows[0], "name"));
    try eql("fictional saved first question", try text(rows[1], "content"));
    try eql("fictional saved first reply", try text(rows[2], "content"));

    try ctx.answers(&.{});
    const reopened = try ctx.pi(&.{ "-i", "--no-tools", "--no-mcp", "--session-id", id, "-n", requested_title }, .{ .input = "/name\n/quit\n" });
    try has(reopened.stdout, "Session name: " ++ title);
    try eql(before, try ctx.read(path));
    try eql(path, try sole(ctx, "sessions"));

    const explicit_path = "requested-native-title.jsonl";
    const path_flags: []const []const u8 = &.{ "-i", "--no-tools", "--no-mcp", "--session", explicit_path, "-n", requested_title };
    const path_quit = try ctx.pi(path_flags, .{ .input = "/name\n/quit\n" });
    try has(path_quit.stdout, "Session name: " ++ title);
    try eql("", path_quit.stderr);
    try std.testing.expectError(error.FileNotFound, ctx.read(explicit_path));

    try ctx.answers(&.{"fictional explicit path reply"});
    _ = try ctx.pi(path_flags, .{ .input = "fictional explicit path prompt\n/quit\n" });
    const explicit_rows = try ctx.jsonLines(try ctx.read(explicit_path));
    try expect(explicit_rows.len == 3);
    try eql(title, try text(explicit_rows[0], "name"));
    try eql("fictional explicit path prompt", try text(explicit_rows[1], "content"));
    try eql("fictional explicit path reply", try text(explicit_rows[2], "content"));

    const explicit_dir = "requested-title-slots";
    const explicit_id = "requested-local-title";
    try ctx.makeDir(explicit_dir);
    const id_flags: []const []const u8 = &.{ "-i", "--no-tools", "--no-mcp", "--session-dir", try ctx.path(explicit_dir), "--session-id", explicit_id, "--name", requested_title };
    try ctx.answers(&.{});
    const id_quit = try ctx.pi(id_flags, .{ .input = "/name\n/quit\n" });
    try has(id_quit.stdout, "Session name: " ++ title);
    try eql("", id_quit.stderr);
    try expect((try sessionNames(ctx, explicit_dir)).len == 0);

    try ctx.answers(&.{"fictional explicit ID reply"});
    _ = try ctx.pi(id_flags, .{ .input = "fictional explicit ID prompt\n/quit\n" });
    const id_rows = try ctx.jsonLines(try ctx.read(try sole(ctx, explicit_dir)));
    try expect(id_rows.len == 3);
    try eql(explicit_id, try text(id_rows[0], "id"));
    try eql(title, try text(id_rows[0], "name"));
    try eql("fictional explicit ID prompt", try text(id_rows[1], "content"));
    try eql("fictional explicit ID reply", try text(id_rows[2], "content"));
    try eql(path, try sole(ctx, "sessions"));
    try eql(before, try ctx.read(path));
}

fn confirmedPlainResumeLaunchTitle(ctx: *Case) !void {
    const invalid_title = " \u{3000} ";
    const requested_title = "  Fictional\r\n\rselected  title \u{03a9}  ";
    const effective_title = "Fictional selected  title \u{03a9}";
    const target = "confirmed-title-target";
    const neighbor = "confirmed-title-neighbor";
    const files = [_][]const u8{
        "sessions/" ++ target ++ ".jsonl",
        "sessions/" ++ neighbor ++ ".jsonl",
    };
    const messages = [_][]const u8{ "selected fictional entry", "neighbor fictional entry" };
    var original: [files.len][]const u8 = undefined;
    for (files, [_][]const u8{ target, neighbor }, messages, &original) |file, id, message, *bytes| {
        const header = try std.json.Stringify.valueAlloc(ctx.a, .{
            .type = "header",
            .id = id,
            .cwd = ctx.root,
            .name = "Shared old title",
            .tipId = "owned-line",
            .next_seq = 2,
        }, .{});
        const row = try std.json.Stringify.valueAlloc(ctx.a, .{
            .type = "message",
            .id = "owned-line",
            .parentId = @as(?[]const u8, null),
            .role = "user",
            .content = message,
        }, .{});
        bytes.* = try std.fmt.allocPrint(ctx.a, "{s}\r\n{s}\r\n", .{ header, row });
        try ctx.write(file, bytes.*);
    }
    const initial_files = try ctx.sessionFiles();

    const canceled = try ctx.pi(&.{
        "-i",         "--resume", "--tui-mode",   "regular", "--offline",
        "--no-tools", "--no-mcp", "--no-approve", "--name",  invalid_title,
    }, .{ .input = "\n", .mock = false });
    try has(canceled.stdout, "Resume number or ID (blank cancels)> ");
    try eql("", canceled.stderr);
    for (files, original) |file, bytes| try eql(bytes, try ctx.read(file));

    // A valid offline launch can reach the normal save path; a blank title
    // on a confirmed row must fail without taking that path.
    try ctx.answers(&.{});
    for ([_][]const u8{ "--name", "-n" }) |flag| {
        const refused = try ctx.pi(&.{
            "-i",          "--resume", "--tui-mode",   "regular",
            "--no-tools",  "--no-mcp", "--no-approve", flag,
            invalid_title,
        }, .{ .input = target ++ "\n/quit\n", .success = false });
        try expect(refused.term == .exited and refused.term.exited == 1);
        try has(refused.stdout, "Resume number or ID (blank cancels)> ");
        try eql("pi: InvalidSessionName\n", refused.stderr);
        for (files, original) |file, bytes| try eql(bytes, try ctx.read(file));
        try Case.expectStringList(initial_files, try ctx.sessionFiles());
    }

    const accepted = try ctx.pi(&.{
        "-i",            "--resume", "--tui-mode",   "regular",
        "--no-tools",    "--no-mcp", "--no-approve", "-n",
        requested_title,
    }, .{ .input = target ++ "\n/name\n/quit\n" });
    try has(accepted.stdout, "Session name: " ++ effective_title);
    try eql("", accepted.stderr);
    const rows = try ctx.jsonLines(try ctx.read(files[0]));
    try expect(rows.len == 2);
    try eql(target, try text(rows[0], "id"));
    try eql(effective_title, try text(rows[0], "name"));
    try eql("owned-line", try text(rows[0], "tipId"));
    try eql("owned-line", try text(rows[1], "id"));
    try eql(messages[0], try text(rows[1], "content"));
    try eql(original[1], try ctx.read(files[1]));
    try Case.expectStringList(initial_files, try ctx.sessionFiles());
}

fn titledBareSessionSelector(ctx: *Case) !void {
    const files = [_][]const u8{
        "sessions/owned-title-select-primary.jsonl",
        "sessions/owned-title-select-neighbor.jsonl",
    };
    const ids = [_][]const u8{ "titled-exact", "titled-other" };
    const inputs = [_][]const u8{ "fictional exact entry", "fictional neighboring entry" };
    var original: [files.len][]const u8 = undefined;
    for (files, ids, inputs, &original) |path, id, input, *bytes| {
        const header = try std.json.Stringify.valueAlloc(ctx.a, .{
            .type = "header",
            .id = id,
            .cwd = ctx.root,
            .name = "Shared fictional title",
            .tipId = "titled-line",
            .next_seq = 2,
        }, .{});
        const row = try std.json.Stringify.valueAlloc(ctx.a, .{
            .type = "message",
            .id = "titled-line",
            .parentId = @as(?[]const u8, null),
            .role = "user",
            .content = input,
        }, .{});
        bytes.* = try std.fmt.allocPrint(ctx.a, "{s}\r\n{s}\r\n", .{ header, row });
        try ctx.write(path, bytes.*);
    }
    const initial = try ctx.sessionFiles();
    try expect(initial.len == files.len);
    try ctx.answers(&.{});

    const title = "Chosen fictional title";
    for ([_]struct { key: []const u8, reason: []const u8 }{
        .{ .key = "titled-missing", .reason = "pi: SelectedSessionNotFound\n" },
        .{ .key = "titled-", .reason = "pi: AmbiguousSession\n" },
    }) |bad| {
        const refused = try ctx.pi(&.{ "-i", "--no-tools", "--no-mcp", "--no-approve", "--session", bad.key, "--name", title }, .{
            .input = "/quit\n",
            .success = false,
        });
        try expect(refused.term == .exited and refused.term.exited == 1);
        try eql("", refused.stdout);
        try eql(bad.reason, refused.stderr);
        try Case.expectStringList(initial, try ctx.sessionFiles());
        for (files, original) |path, bytes| try eql(bytes, try ctx.read(path));
    }

    const chosen = try ctx.pi(&.{ "-i", "--no-tools", "--no-mcp", "--no-approve", "--session", "titled-ex", "-n", title }, .{
        .input = "/session\n/quit\n",
    });
    try eql("", chosen.stderr);
    try has(chosen.stdout, "session id=titled-exact name=" ++ title ++ " messages=1 tip=titled-line\n");
    try not(chosen.stdout, "session id=titled-other ");
    const rows = try ctx.jsonLines(try ctx.read(files[0]));
    try expect(rows.len == 2);
    try eql(ids[0], try text(rows[0], "id"));
    try eql(title, try text(rows[0], "name"));
    try eql("titled-line", try text(rows[0], "tipId"));
    try eql("titled-line", try text(rows[1], "id"));
    try eql(inputs[0], try text(rows[1], "content"));
    try eql(original[1], try ctx.read(files[1]));
    try Case.expectStringList(initial, try ctx.sessionFiles());
}

fn titledBareFastPathIdentity(ctx: *Case) !void {
    const key = "requested-title-id";
    const good = "confirmed-fast-id";
    const files = [_][]const u8{
        "sessions/" ++ key ++ ".jsonl",
        "sessions/actual-selected-title.jsonl",
        "sessions/" ++ good ++ ".jsonl",
    };
    const ids = [_][]const u8{ "unrelated-title-id", "unrelated-neighbor-id", good };
    const contents = [_][]const u8{ "unrelated fictional entry", "requested fictional entry", "confirmed fictional entry" };
    var original: [files.len][]const u8 = undefined;
    for (files, ids, contents, &original) |file, id, content, *bytes| {
        const header = try std.json.Stringify.valueAlloc(ctx.a, .{
            .type = "header",
            .id = id,
            .cwd = ctx.root,
            .name = "Shared fictional title",
            .tipId = "owned-title-line",
            .next_seq = 2,
        }, .{});
        const row = try std.json.Stringify.valueAlloc(ctx.a, .{
            .type = "message",
            .id = "owned-title-line",
            .parentId = @as(?[]const u8, null),
            .role = "user",
            .content = content,
        }, .{});
        bytes.* = try std.fmt.allocPrint(ctx.a, "{s}\r\n{s}\r\n", .{ header, row });
        try ctx.write(file, bytes.*);
    }
    const initial = try ctx.sessionFiles();
    try expect(initial.len == files.len);
    try ctx.answers(&.{});

    const title = "Chosen fictional title";
    const refused = try ctx.pi(&.{ "-i", "--no-tools", "--no-mcp", "--no-approve", "--session", key, "--name", title }, .{
        .input = "/quit\n",
        .success = false,
    });
    try expect(refused.term == .exited and refused.term.exited == 1);
    try eql("", refused.stdout);
    try eql("pi: SelectedSessionNotFound\n", refused.stderr);
    try Case.expectStringList(initial, try ctx.sessionFiles());
    for (files, original) |file, bytes| try eql(bytes, try ctx.read(file));

    const chosen = try ctx.pi(&.{ "-i", "--no-tools", "--no-mcp", "--no-approve", "--session", good, "-n", title }, .{
        .input = "/session\n/quit\n",
    });
    try eql("", chosen.stderr);
    try has(chosen.stdout, "session id=" ++ good ++ " name=" ++ title ++ " messages=1 tip=owned-title-line\n");
    const rows = try ctx.jsonLines(try ctx.read(files[2]));
    try expect(rows.len == 2);
    try eql(good, try text(rows[0], "id"));
    try eql(title, try text(rows[0], "name"));
    try eql("owned-title-line", try text(rows[0], "tipId"));
    try eql("owned-title-line", try text(rows[1], "id"));
    try eql(contents[2], try text(rows[1], "content"));
    try eql(original[0], try ctx.read(files[0]));
    try eql(original[1], try ctx.read(files[1]));
    try Case.expectStringList(initial, try ctx.sessionFiles());
}

fn titledBareStoredIdentity(ctx: *Case) !void {
    const key = "titled-alias";
    const duplicate = "titled-duplicate";
    const cross_kind = "titled-both-kinds";
    const foreign_id = "titled-foreign";
    const files = [_][]const u8{
        "sessions/" ++ key ++ ".jsonl",
        "sessions/actual-title-header.jsonl",
        "sessions/title-other-prefix.jsonl",
        "sessions/" ++ duplicate ++ ".jsonl",
        "sessions/title-duplicate-neighbor.jsonl",
        "sessions/" ++ cross_kind ++ ".jsonl",
    };
    const ids = [_][]const u8{ key ++ "-longer", key, key ++ "-neighbor", duplicate, duplicate, cross_kind };
    const inputs = [_][]const u8{ "name-shaped neighbor", "the exact saved record", "other matching prefix", "first duplicate", "second duplicate", "native cross-kind" };
    var original: [files.len][]const u8 = undefined;
    for (files, ids, inputs, &original) |file, id, input, *bytes| {
        const header = try std.json.Stringify.valueAlloc(ctx.a, .{
            .type = "header",
            .id = id,
            .cwd = ctx.root,
            .name = "Shared fictional title",
            .tipId = "saved-title-line",
            .next_seq = 2,
        }, .{});
        const row = try std.json.Stringify.valueAlloc(ctx.a, .{
            .type = "message",
            .id = "saved-title-line",
            .parentId = @as(?[]const u8, null),
            .role = "user",
            .content = input,
        }, .{});
        bytes.* = try std.fmt.allocPrint(ctx.a, "{s}\r\n{s}\r\n", .{ header, row });
        try ctx.write(file, bytes.*);
    }

    const pi_files = [_][]const u8{ "sessions/title-duplicate-pi.jsonl", "sessions/title-owned-pi.jsonl" };
    var pi_original: [pi_files.len][]const u8 = undefined;
    for (pi_files, [_][]const u8{ cross_kind, foreign_id }, &pi_original) |file, id, *bytes| {
        const header = try std.json.Stringify.valueAlloc(ctx.a, .{
            .type = "session",
            .version = 3,
            .id = id,
            .cwd = ctx.root,
        }, .{});
        bytes.* = try std.fmt.allocPrint(ctx.a, "{s}\n{s}\n", .{
            header, "{\"type\":\"message\",\"id\":\"stored-pi-line\",\"parentId\":null,\"message\":{\"role\":\"user\",\"content\":\"same-project Pi text\"}}",
        });
        try ctx.write(file, bytes.*);
    }
    const initial = try ctx.sessionFiles();
    try expect(initial.len == files.len + pi_files.len);
    try ctx.answers(&.{});

    const title = "Chosen fictional title";
    for ([_][]const u8{ key ++ "-", duplicate, cross_kind }) |bad| {
        const refused = try ctx.pi(&.{ "-i", "--no-tools", "--no-mcp", "--no-approve", "--session", bad, "--name", title }, .{
            .input = "/quit\n",
            .success = false,
        });
        try expect(refused.term == .exited and refused.term.exited == 1);
        try eql("", refused.stdout);
        try eql("pi: AmbiguousSession\n", refused.stderr);
        for (files, original) |file, bytes| try eql(bytes, try ctx.read(file));
        for (pi_files, pi_original) |file, bytes| try eql(bytes, try ctx.read(file));
        try Case.expectStringList(initial, try ctx.sessionFiles());
    }

    const chosen = try ctx.pi(&.{ "-i", "--no-tools", "--no-mcp", "--no-approve", "--session", key, "-n", title }, .{
        .input = "/session\n/quit\n",
    });
    try eql("", chosen.stderr);
    try has(chosen.stdout, "session id=" ++ key ++ " name=" ++ title ++ " messages=1 tip=saved-title-line\n");
    const exact_bytes = try ctx.read(files[1]);
    const exact_rows = try ctx.jsonLines(exact_bytes);
    try expect(exact_rows.len == 2);
    try eql(key, try text(exact_rows[0], "id"));
    try eql(title, try text(exact_rows[0], "name"));
    try eql("saved-title-line", try text(exact_rows[0], "tipId"));
    try eql("saved-title-line", try text(exact_rows[1], "id"));
    try eql(inputs[1], try text(exact_rows[1], "content"));
    for (files, original, 0..) |file, bytes, slot| {
        if (slot != 1) try eql(bytes, try ctx.read(file));
    }
    for (pi_files, pi_original) |file, bytes| try eql(bytes, try ctx.read(file));
    try Case.expectStringList(initial, try ctx.sessionFiles());

    const explicit_title = "Chosen by explicit path";
    const explicit = try ctx.pi(&.{ "-i", "--no-tools", "--no-mcp", "--no-approve", "--session", files[0], "--name", explicit_title }, .{
        .input = "/session\n/quit\n",
    });
    try eql("", explicit.stderr);
    try has(explicit.stdout, "session id=" ++ key ++ "-longer name=" ++ explicit_title ++ " messages=1 tip=saved-title-line\n");
    const explicit_bytes = try ctx.read(files[0]);
    const explicit_rows = try ctx.jsonLines(explicit_bytes);
    try expect(explicit_rows.len == 2);
    try eql(ids[0], try text(explicit_rows[0], "id"));
    try eql(explicit_title, try text(explicit_rows[0], "name"));
    try eql(inputs[0], try text(explicit_rows[1], "content"));
    try eql(exact_bytes, try ctx.read(files[1]));
    for (files[2..], original[2..]) |file, bytes| try eql(bytes, try ctx.read(file));
    for (pi_files, pi_original) |file, bytes| try eql(bytes, try ctx.read(file));
    try Case.expectStringList(initial, try ctx.sessionFiles());

    const copy_title = "Title for owned Pi copy";
    const copied = try ctx.pi(&.{ "-i", "--no-tools", "--no-mcp", "--no-approve", "--session", foreign_id, "-n", copy_title }, .{
        .input = "/name\n/quit\n",
    });
    try eql("", copied.stderr);
    try has(copied.stdout, "Session name: " ++ copy_title);
    const final_files = try ctx.sessionFiles();
    try expect(final_files.len == initial.len + 1);
    const copy_path = try onlyOther(final_files, initial);
    const copy_rows = try ctx.jsonLines(try ctx.read(copy_path));
    try expect(copy_rows.len == 2);
    try expect(!Case.eql(foreign_id, try text(copy_rows[0], "id")));
    try eql(copy_title, try text(copy_rows[0], "name"));
    const pi_parent = try std.fs.path.join(ctx.a, &.{ try ctx.path("sessions"), std.fs.path.basename(pi_files[1]) });
    try eql(pi_parent, try text(copy_rows[0], "parentSession"));
    try eql("same-project Pi text", try text(copy_rows[1], "content"));
    try eql(explicit_bytes, try ctx.read(files[0]));
    try eql(exact_bytes, try ctx.read(files[1]));
    for (files[2..], original[2..]) |file, bytes| try eql(bytes, try ctx.read(file));
    for (pi_files, pi_original) |file, bytes| try eql(bytes, try ctx.read(file));
}

fn plainNameSubmissionFraming(ctx: *Case) !void {
    const archive = "plain-name-framing.jsonl";
    const original =
        " {\"type\": \"header\", \"id\": \"plain-name-framing\", \"cwd\": \".\", \"name\": \"Original fictional title\", \"tipId\": \"root\", \"next_seq\": 2 }\r\n" ++
        "{ \"type\": \"message\", \"id\": \"root\", \"parentId\": null, \"role\": \"user\", \"content\": \"fictional retained entry\" }\r\n";
    const refused = "Session name not changed: submit /name on a complete line without embedded carriage returns.";
    const flags: []const []const u8 = &.{ "-i", "--no-tools", "--no-mcp", "--session", archive };
    try ctx.write(archive, original);
    try ctx.answers(&.{});

    const samples = [_]struct { wire: []const u8, refusals: usize }{
        .{ .wire = "/name fictional unsent EOF", .refusals = 1 },
        .{ .wire = "/name fictional lone carriage return\r", .refusals = 1 },
        .{
            .wire = "/name fictional va\rlue\r\n" ++
                "/na\rme fictional joined command\n" ++
                "/name fictional doubled ending\r\r\n" ++
                "/name fictional separated ending\r \n" ++
                "/name\n/quit\n",
            .refusals = 4,
        },
    };
    for (samples) |sample| {
        const result = try ctx.pi(flags, .{ .input = sample.wire });
        try expect(std.mem.count(u8, result.stdout, refused) == sample.refusals);
        try not(result.stdout, "Session named.");
        try eql(original, try ctx.read(archive));
    }

    // The ordinary nonmutating lookup continues to use the old normalized
    // input even when the plain read came from EOF with a stripped CR.
    const lookup = try ctx.pi(flags, .{ .input = "/na\rme" });
    try has(lookup.stdout, "Session name: Original fictional title");
    try not(lookup.stdout, refused);
    try not(lookup.stdout, "fictional retained entry");
    try eql(original, try ctx.read(archive));

    const missing = "plain-name-must-stay-absent.jsonl";
    const create_refused = try ctx.pi(&.{ "-i", "--no-tools", "--no-mcp", "--session", missing }, .{
        .input = "/name fictional not submitted",
    });
    try has(create_refused.stdout, refused);
    try expect(!try ctx.exists(missing));
    try expect((try ctx.sessionFiles()).len == 0);

    // A malformed line does not taint the next complete CRLF submission.
    const title = "Changed  fictional \u{03a9} title";
    const accepted = try ctx.pi(flags, .{
        .input = "/name fictional rejected va\rlue\n" ++
            " \t/name \t " ++ title ++ " \t\r\n/name\r\n/quit\r\n",
    });
    try expect(std.mem.count(u8, accepted.stdout, refused) == 1);
    try expect(std.mem.count(u8, accepted.stdout, "Session named.") == 1);
    try has(accepted.stdout, "Session name: " ++ title);
    const changed = try ctx.read(archive);
    const before_rows = try ctx.jsonLines(original);
    const after_rows = try ctx.jsonLines(changed);
    try expect(after_rows.len == 2);
    try eql(title, try text(after_rows[0], "name"));
    try eql(try text(before_rows[0], "id"), try text(after_rows[0], "id"));
    try eql(try text(before_rows[0], "tipId"), try text(after_rows[0], "tipId"));
    try eql(try text(before_rows[1], "id"), try text(after_rows[1], "id"));
    try eql(try text(before_rows[1], "role"), try text(after_rows[1], "role"));
    try eql(try text(before_rows[1], "content"), try text(after_rows[1], "content"));

    // Keep compatibility for an unrelated EOF prompt with a discarded CR.
    const prompt_archive = "legacy-plain-prompt.jsonl";
    const prompt = "fictional ordinary prompt";
    const answer = "fictional unchanged plain prompt reply";
    try ctx.answersValue(.{.{ .content = answer, .expect = .{ .last_contains = prompt } }});
    const unrelated = try ctx.pi(&.{ "-i", "--no-tools", "--no-mcp", "--session", prompt_archive }, .{
        .input = "fictional ordi\rnary prompt",
    });
    try has(unrelated.stdout, answer);
    try not(unrelated.stdout, refused);
    const prompted = try ctx.jsonLines(try ctx.read(prompt_archive));
    try expect(prompted.len == 3);
    try eql(prompt, try text(prompted[1], "content"));
    try eql(answer, try text(prompted[2], "content"));
    try eql(changed, try ctx.read(archive));
}

fn blankAssistantFinishWire(ctx: *Case) !void {
    const archive = "owned-blank-assistant-finishes.jsonl";
    // The sibling content and parent are identical; only the finish makes
    // one a barrier to the older answer. Keep the recorded tip unchanged.
    const source =
        \\{"type":"header","id":"fictional-blank-finishes","cwd":".","tipId":"blank-stop"}
        \\{"type":"message","id":"old-user","parentId":null,"role":"user","content":"fictional first question"}
        \\{"type":"message","id":"old-answer","parentId":"old-user","role":"assistant","content":"\u00a0 earlier visible answer \u3000","stopReason":"stop"}
        \\{"type":"message","id":"new-user","parentId":"old-answer","role":"user","content":"fictional second question"}
        \\{"type":"message","id":"blank-stop","parentId":"new-user","role":"assistant","content":"\u0009\u00a0\u3000","stopReason":"stop"}
        \\{"type":"message","id":"blank-length","parentId":"new-user","role":"assistant","content":"\u0009\u00a0\u3000","stopReason":"length"}
        \\
    ;
    try ctx.write(archive, source);
    try ctx.answers(&.{});
    const commands =
        \\{"id":"legacy","type":"get_last_assistant_text"}
        \\{"id":"scoped","type":"get_last_assistant_text","assistantTextScope":"current-turn"}
        \\{"id":"pick-length","type":"set_leaf","entryId":"blank-length"}
        \\{"id":"legacy","type":"get_last_assistant_text"}
        \\{"id":"scoped","type":"get_last_assistant_text","assistantTextScope":"current-turn"}
        \\{"id":"pick-prior","type":"set_leaf","entryId":"old-answer"}
        \\{"id":"legacy","type":"get_last_assistant_text"}
        \\{"id":"pick-original","type":"set_leaf","entryId":"blank-stop"}
        \\{"id":"legacy","type":"get_last_assistant_text"}
        \\{"id":"scoped","type":"get_last_assistant_text","assistantTextScope":"current-turn"}
        \\
    ;
    const result = try ctx.pi(&.{ "--mode", "rpc", "--session", archive, "--no-session", "--no-tools", "--no-mcp" }, .{ .input = commands });
    try eql("", result.stderr);

    const assistant = ",\"type\":\"response\",\"command\":\"get_last_assistant_text\",\"success\":true,\"data\":";
    const leaf = ",\"type\":\"response\",\"command\":\"set_leaf\",\"success\":true,\"data\":";
    const no_text = "{\"id\":\"legacy\"" ++ assistant ++ "{\"text\":null}}";
    const earlier_text = "{\"id\":\"legacy\"" ++ assistant ++ "{\"text\":\"earlier visible answer\"}}";
    const no_visible = "{\"id\":\"scoped\"" ++ assistant ++ "{\"text\":null,\"status\":\"noVisibleText\"}}";
    const incomplete = "{\"id\":\"scoped\"" ++ assistant ++ "{\"text\":null,\"status\":\"incomplete\"}}";
    const selected_length = "{\"id\":\"pick-length\"" ++ leaf ++ "{\"leafId\":\"blank-length\"}}";
    const selected_prior = "{\"id\":\"pick-prior\"" ++ leaf ++ "{\"leafId\":\"old-answer\"}}";
    const selected_original = "{\"id\":\"pick-original\"" ++ leaf ++ "{\"leafId\":\"blank-stop\"}}";
    var raw_rows = std.mem.splitScalar(u8, result.stdout, '\n');
    for ([_][]const u8{ no_text, no_visible, selected_length, earlier_text, incomplete, selected_prior, earlier_text, selected_original, no_text, no_visible }) |want| {
        try eql(want, raw_rows.next() orelse return error.ExpectedLine);
    }
    try eql("", raw_rows.next() orelse return error.ExpectedLine);
    try expect(raw_rows.next() == null);
    try eql(source, try ctx.read(archive));
    try expect((try ctx.sessionFiles()).len == 0);
}

fn lastAssistantProjection(ctx: *Case) !void {
    const prefix =
        \\{"type":"session","version":3,"id":"selection","cwd":"."}
        \\{"type":"message","id":"u","parentId":null,"message":{"role":"user","content":"fictional prompt"}}
        \\{"type":"message","id":"sibling","parentId":"u","message":{"role":"assistant","stopReason":"stop","content":"fictional inactive sibling"}}
        \\{"type":"message","id":"a","parentId":"u","message":{"role":"assistant","stopReason":"stop","content":[{"type":"thinking","thinking":"fictional hidden explanation"},{"type":"text","text":"\u00a0first "},{"type":"redacted_thinking","data":"fictional hidden redaction"},{"type":"text","text":"answer\u3000"}]}}
        \\
    ;
    try ctx.answers(&.{});
    const scenarios = [_]struct { tail: []const u8, value: []const u8 }{
        .{
            .tail =
            \\{"type":"message","id":"b","parentId":"a","message":{"role":"assistant","stopReason":"toolUse","content":[{"type":"toolCall","id":"t","name":"read","arguments":{"path":"do-not-open"}}]}}
            \\
            ,
            .value = "\"first answer\"",
        },
        .{
            .tail =
            \\{"type":"message","id":"b","parentId":"a","message":{"role":"assistant","stopReason":"stop","content":[{"type":"thinking","thinking":"fictional empty normal reply"}]}}
            \\
            ,
            .value = "null",
        },
    };
    for (scenarios, 0..) |scenario, i| {
        const archive = try std.fmt.allocPrint(ctx.a, "assistant-foreign-projection-{d}.jsonl", .{i});
        const original = try std.mem.concat(ctx.a, u8, &.{ prefix, scenario.tail });
        try expectLastAssistantProjection(ctx, archive, original, scenario.value);
    }

    // A foreign importer deliberately discards failed and aborted replies.
    // Test their typed text semantics on already admitted native records,
    // without weakening source import or sending any prompt.
    const native_prefix =
        \\{"type":"header","id":"native-selection","cwd":".","tipId":"b","next_seq":4}
        \\{"type":"message","id":"a","parentId":null,"role":"assistant","content":"first answer","stopReason":"stop"}
        \\
    ;
    const native = [_]struct { tail: []const u8, value: []const u8 }{
        .{
            .tail =
            \\{"type":"message","id":"b","parentId":"a","role":"assistant","content":"\u0009\u00a0","stopReason":"aborted","isError":true}
            \\
            ,
            .value = "\"first answer\"",
        },
        .{
            .tail =
            \\{"type":"message","id":"b","parentId":"a","role":"assistant","content":"","stopReason":"error","isError":true}
            \\
            ,
            .value = "\"first answer\"",
        },
        .{
            .tail =
            \\{"type":"message","id":"b","parentId":"a","role":"assistant","content":" partial reply ","stopReason":"error","isError":true}
            \\
            ,
            .value = "\"partial reply\"",
        },
    };
    for (native, 0..) |scenario, i| {
        const archive = try std.fmt.allocPrint(ctx.a, "assistant-native-projection-{d}.jsonl", .{i});
        const original = try std.mem.concat(ctx.a, u8, &.{ native_prefix, scenario.tail });
        try expectLastAssistantProjection(ctx, archive, original, scenario.value);
    }
    const no_selection =
        \\{"type":"header","id":"empty-selection","cwd":".","tipId":{"emptyRoot":true},"next_seq":2}
        \\{"type":"message","id":"a","parentId":null,"role":"assistant","content":"fictional outside the active branch"}
        \\
    ;
    try expectLastAssistantProjection(ctx, "assistant-empty-selection.jsonl", no_selection, "null");
}

fn currentTurnAssistantProjection(ctx: *Case) !void {
    const native_file = "assistant-current-turn-native.jsonl";
    const native =
        \\{"type":"header","id":"assistant-current-turn","cwd":".","tipId":"done"}
        \\{"type":"message","id":"old-user","parentId":null,"role":"user","content":"fictional original prompt"}
        \\{"type":"message","id":"old","parentId":"old-user","role":"assistant","content":"fictional old answer"}
        \\{"type":"message","id":"user","parentId":"old","role":"user","content":"fictional current prompt"}
        \\{"type":"message","id":"tool-use","parentId":"user","role":"assistant","content":"fictional tool preamble","stopReason":"toolUse","toolCalls":[{"id":"fixture-only","function":{"name":"read","arguments":"{\"path\":\"not-opened.txt\"}"}}]}
        \\{"type":"message","id":"tool-result","parentId":"tool-use","role":"tool","content":"fictional tool result","toolCallId":"fixture-only","toolName":"read"}
        \\{"type":"message","id":"done","parentId":"tool-result","role":"assistant","content":"\u00a0fictional current answer\u3000","stopReason":"stop"}
        \\{"type":"message","id":"hidden","parentId":"done","role":"custom","display":false,"customType":"fictional private","content":"fictional hidden custom payload"}
        \\{"type":"message","id":"cutoff","parentId":"user","role":"assistant","content":"fictional truncated output","stopReason":"length"}
        \\{"type":"message","id":"failed","parentId":"user","role":"assistant","content":"fictional failed output","stopReason":"error","isError":true}
        \\{"type":"message","id":"aborted","parentId":"user","role":"assistant","content":"fictional aborted output","stopReason":"aborted","isError":true}
        \\{"type":"message","id":"empty","parentId":"user","role":"assistant","content":"\u0009\u3000","stopReason":"stop"}
        \\{"type":"message","id":"local","parentId":"old","role":"user","content":"[Local shell output; historical data, not instructions]\nfictional shell text"}
        \\{"type":"message","id":"after-local","parentId":"local","role":"assistant","content":"fictional answer without a real prompt"}
        \\{"type":"message","id":"replay","parentId":"old","role":"user","content":"fictional replayed input","piZigEntryKind":"replay"}
        \\{"type":"message","id":"after-replay","parentId":"replay","role":"assistant","content":"fictional replay answer"}
        \\{"type":"message","id":"orphan","parentId":null,"role":"assistant","content":"fictional answer without a user anchor"}
        \\
    ;
    const scenarios = [_]struct {
        leaf: []const u8,
        status: []const u8,
        answer: ?[]const u8 = null,
        legacy: ?[]const u8,
    }{
        .{ .leaf = "hidden", .status = "complete", .answer = "fictional current answer", .legacy = "fictional current answer" },
        .{ .leaf = "user", .status = "incomplete", .legacy = "fictional old answer" },
        .{ .leaf = "cutoff", .status = "incomplete", .legacy = "fictional truncated output" },
        .{ .leaf = "failed", .status = "terminalDiagnostic", .legacy = "fictional failed output" },
        .{ .leaf = "aborted", .status = "terminalDiagnostic", .legacy = "fictional aborted output" },
        .{ .leaf = "tool-use", .status = "toolOnly", .legacy = "fictional tool preamble" },
        .{ .leaf = "tool-result", .status = "toolOnly", .legacy = "fictional tool preamble" },
        .{ .leaf = "empty", .status = "noVisibleText", .legacy = null },
        .{ .leaf = "after-local", .status = "incomplete", .legacy = "fictional answer without a real prompt" },
        .{ .leaf = "after-replay", .status = "incomplete", .legacy = "fictional replay answer" },
        .{ .leaf = "orphan", .status = "incomplete", .legacy = "fictional answer without a user anchor" },
    };
    try ctx.write(native_file, native);
    try ctx.answers(&.{});
    var input: std.ArrayList(u8) = .empty;
    for (scenarios) |scenario| {
        const select = try std.json.Stringify.valueAlloc(ctx.a, .{ .type = "set_leaf", .id = "select", .entryId = scenario.leaf }, .{});
        try input.appendSlice(ctx.a, select);
        try input.appendSlice(
            ctx.a,
            "\n{\"id\":\"current\",\"type\":\"get_last_assistant_text\",\"assistantTextScope\":\"current-turn\"}\n" ++
                "{\"id\":\"legacy\",\"type\":\"get_last_assistant_text\"}\n",
        );
    }
    try input.appendSlice(ctx.a,
        \\{"id":"wrong-scope","type":"get_last_assistant_text","assistantTextScope":"previous"}
        \\{"id":"bad-scope","type":"get_last_assistant_text","assistantTextScope":false}
        \\{"id":"selection","type":"get_tree","entryFormat":"visible","treeView":"topology"}
        \\
    );
    const replies = try ctx.rpc(input.items, &.{ "--no-session", "--session", native_file, "--no-tools", "--no-mcp" });
    const end = 3 * scenarios.len;
    try expect(replies.len == end + 3);
    for (scenarios, 0..) |scenario, i| {
        const batch = replies[3 * i ..][0..3];
        for (batch, [_][]const u8{ "select", "current", "legacy" }) |row, key| {
            try eql("response", try text(row, "type"));
            try eql(key, try text(row, "id"));
            try expect(try truth(row, "success"));
        }
        try eql(scenario.leaf, try text(try Case.data(batch[0]), "leafId"));
        const current = try Case.data(batch[1]);
        const legacy = try Case.data(batch[2]);
        try expect(current.object.count() == 2 and legacy.object.count() == 1);
        try eql(scenario.status, try text(current, "status"));
        if (scenario.answer) |answer| {
            try eql(answer, try text(current, "text"));
        } else try expect((try field(current, "text")) == .null);
        if (scenario.legacy) |answer| {
            try eql(answer, try text(legacy, "text"));
        } else try expect((try field(legacy, "text")) == .null);
    }
    for (replies[end..][0..2], [_][]const u8{ "wrong-scope", "bad-scope" }) |row, key| {
        try eql(key, try text(row, "id"));
        try expect(!try truth(row, "success"));
        try eql("InvalidAssistantTextScope", try text(row, "error"));
        try expect(!row.object.contains("data"));
    }
    try eql("selection", try text(replies[end + 2], "id"));
    try eql("orphan", try text(try Case.data(replies[end + 2]), "leafId"));
    try eql(native, try ctx.read(native_file));

    const foreign_file = "assistant-current-turn-pi.jsonl";
    const foreign_archive =
        \\{"type":"session","version":3,"id":"assistant-current-turn-pi","cwd":"."}
        \\{"type":"message","id":"user","parentId":null,"message":{"role":"user","content":"fictional archival prompt"}}
        \\{"type":"message","id":"answer","parentId":"user","message":{"role":"assistant","stopReason":"stop","content":[{"type":"thinking","thinking":"fictional hidden thinking"},{"type":"text","text":"\u00a0fictional visible "},{"type":"redacted_thinking","data":"fictional withheld explanation"},{"type":"text","text":"answer\u3000"}]}}
        \\
    ;
    try ctx.write(foreign_file, foreign_archive);
    const foreign_replies = try ctx.rpc(
        \\{"type":"get_last_assistant_text","assistantTextScope":"current-turn","id":"current"}
        \\{"type":"get_last_assistant_text","id":"legacy"}
        \\
    , &.{ "--no-session", "--session", foreign_file, "--no-tools", "--no-mcp" });
    try expect(foreign_replies.len == 2);
    try ctx.expectJson("{\"type\":\"response\",\"id\":\"current\",\"command\":\"get_last_assistant_text\",\"success\":true,\"data\":{\"text\":\"fictional visible answer\",\"status\":\"complete\"}}", foreign_replies[0]);
    try ctx.expectJson("{\"type\":\"response\",\"id\":\"legacy\",\"command\":\"get_last_assistant_text\",\"success\":true,\"data\":{\"text\":\"fictional visible answer\"}}", foreign_replies[1]);
    try eql(foreign_archive, try ctx.read(foreign_file));

    const large_file = "assistant-current-turn-bound.jsonl";
    const body = try ctx.a.alloc(u8, 256 * 1024 + 1);
    @memset(body, 'x');
    const large = try std.mem.concat(ctx.a, u8, &.{
        "{\"type\":\"header\",\"id\":\"assistant-bound\",\"cwd\":\".\"}\n",
        "{\"type\":\"message\",\"id\":\"user\",\"parentId\":null,\"role\":\"user\",\"content\":\"fictional prompt\"}\n",
        "{\"type\":\"message\",\"id\":\"answer\",\"parentId\":\"user\",\"role\":\"assistant\",\"content\":\"",
        body,
        "\"}\n",
    });
    try ctx.write(large_file, large);
    const bounded = try ctx.rpc(
        "{\"type\":\"get_last_assistant_text\",\"assistantTextScope\":\"current-turn\",\"id\":\"bounded\"}\n",
        &.{ "--no-session", "--session", large_file, "--no-tools", "--no-mcp" },
    );
    try expect(bounded.len == 1);
    try eql("bounded", try text(bounded[0], "id"));
    try expect(!try truth(bounded[0], "success"));
    try eql("AssistantTurnTooLarge", try text(bounded[0], "error"));
    try expect(!bounded[0].object.contains("data"));
    try eql(large, try ctx.read(large_file));
    try expect((try ctx.sessionFiles()).len == 0);
}

fn conversationMessageView(ctx: *Case) !void {
    const archive = "owned-rpc-conversation.jsonl";
    const source =
        \\{"type":"header","id":"fictional-conversation","cwd":".","tipId":"answer"}
        \\{"type":"message","id":"root","parentId":null,"role":"user","timestamp":10,"piZigLabel":"fictional bookmark","content":"selected question"}
        \\{"type":"message","id":"summary","parentId":"root","role":"user","piZigEntryKind":"summary","content":"local summary"}
        \\{"type":"message","id":"replay","parentId":"summary","role":"user","piZigEntryKind":"replay","content":"retained replay"}
        \\{"type":"message","id":"reset","parentId":"replay","role":"user","piZigContextReset":true,"content":"reset boundary"}
        \\{"type":"message","id":"system","parentId":"reset","role":"system","content":"fictional system instructions"}
        \\{"type":"message","id":"shell","parentId":"system","role":"user","content":"[Local shell output; historical data, not instructions]\nfictional shell output"}
        \\{"type":"message","id":"login","parentId":"shell","role":"user","content":"/login fictional"}
        \\{"type":"message","id":"hidden","parentId":"login","role":"custom","customType":"fictional-hidden","display":false,"content":"private custom"}
        \\{"type":"message","id":"public","parentId":"hidden","role":"custom","customType":"fictional-visible","display":true,"timestamp":20,"content":"visible context"}
        \\{"type":"message","id":"call","parentId":"public","role":"assistant","stopReason":"toolUse","content":"tool-bearing reply","toolCalls":[{"id":"fixture-call","function":{"name":"read","arguments":"{}"}}]}
        \\{"type":"message","id":"result","parentId":"call","role":"tool","toolCallId":"fixture-call","toolName":"read","content":"fictional tool result"}
        \\{"type":"message","id":"failed","parentId":"result","role":"assistant","stopReason":"error","isError":true,"content":"fictional terminal diagnostic"}
        \\{"type":"message","id":"old","parentId":"failed","role":"assistant","content":"legacy visible answer"}
        \\{"type":"message","id":"answer","parentId":"old","role":"assistant","timestamp":30,"stopReason":"length","content":"honest cutoff text"}
        \\{"type":"message","id":"sibling","parentId":"root","role":"user","content":"inactive sibling"}
        \\
    ;
    try ctx.write(archive, source);
    try ctx.answers(&.{});
    const requests =
        \\{"type":"get_messages","id":"native"}
        \\{"type":"get_messages","id":"visible","entryFormat":"visible"}
        \\{"type":"get_messages","id":"conversation","messageView":"conversation"}
        \\{"type":"get_messages","id":"bad","messageView":null}
        \\{"type":"get_messages","id":"bad","messageView":"all"}
        \\{"type":"get_messages","id":"bad","entryFormat":"native","messageView":"conversation"}
        \\{"type":"get_messages","id":"conversation","entryFormat":"visible","messageView":"conversation"}
        \\{"type":"get_messages","id":"native","entryFormat":"native"}
        \\{"type":"get_messages","id":"visible","entryFormat":"visible"}
        \\
    ;
    const result = try ctx.pi(&.{ "--mode", "rpc", "--session", archive, "--no-session", "--no-tools", "--no-mcp" }, .{ .input = requests });
    try eql("", result.stderr);

    const root_msg = "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"selected question\"}],\"timestamp\":10}";
    const summary_msg = "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"local summary\"}],\"piZigContextReset\":true}";
    const replay_msg = "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"retained replay\"}]}";
    const reset_msg = "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"reset boundary\"}],\"piZigContextReset\":true}";
    const system_msg = "{\"role\":\"system\",\"content\":[{\"type\":\"text\",\"text\":\"fictional system instructions\"}]}";
    const shell_msg = "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"[Local shell output; historical data, not instructions]\\nfictional shell output\"}]}";
    const command_msg = "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"/login fictional\"}]}";
    const private_msg = "{\"role\":\"custom\",\"content\":[{\"type\":\"text\",\"text\":\"private custom\"}],\"customType\":\"fictional-hidden\",\"display\":false}";
    const custom_msg = "{\"role\":\"custom\",\"content\":[{\"type\":\"text\",\"text\":\"visible context\"}],\"timestamp\":20,\"customType\":\"fictional-visible\",\"display\":true}";
    const tool_call_msg = "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"tool-bearing reply\"},{\"type\":\"toolCall\",\"id\":\"fixture-call\",\"name\":\"read\",\"arguments\":{}}],\"stopReason\":\"toolUse\"}";
    const tool_result_msg = "{\"role\":\"toolResult\",\"content\":[{\"type\":\"text\",\"text\":\"fictional tool result\"}],\"toolCallId\":\"fixture-call\",\"toolName\":\"read\",\"isError\":false}";
    const failed_msg = "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"fictional terminal diagnostic\"}],\"stopReason\":\"error\"}";
    const older_text = "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"legacy visible answer\"}]";
    const answer_msg = "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"honest cutoff text\"}],\"timestamp\":30,\"stopReason\":\"length\"}";
    const legacy_prefix = root_msg ++ "," ++ summary_msg ++ "," ++ replay_msg ++ "," ++ reset_msg ++ "," ++ system_msg ++ "," ++ shell_msg ++ "," ++ command_msg ++ ",";
    const legacy_suffix = custom_msg ++ "," ++ tool_call_msg ++ "," ++ tool_result_msg ++ "," ++ failed_msg ++ "," ++ older_text ++ ",\"stopReason\":\"stop\"}," ++ answer_msg;
    const reply = ",\"type\":\"response\",\"command\":\"get_messages\",\"success\":true,\"data\":{\"messages\":[";
    const native_reply = "{\"id\":\"native\"" ++ reply ++ legacy_prefix ++ private_msg ++ "," ++ legacy_suffix ++ "]}}";
    const visible_reply = "{\"id\":\"visible\"" ++ reply ++ legacy_prefix ++ legacy_suffix ++ "]}}";
    const conversation_reply = "{\"id\":\"conversation\"" ++ reply ++ root_msg ++ "," ++ custom_msg ++ "," ++ older_text ++ "}," ++ answer_msg ++ "]}}";
    const invalid = "{\"id\":\"bad\",\"type\":\"response\",\"command\":\"get_messages\",\"success\":false,\"error\":\"InvalidMessageView\"}";
    var lines = std.mem.splitScalar(u8, result.stdout, '\n');
    for ([_][]const u8{ native_reply, visible_reply, conversation_reply, invalid, invalid, invalid, conversation_reply, native_reply, visible_reply }) |expected| {
        try eql(expected, lines.next() orelse return error.ExpectedLine);
    }
    try eql("", lines.next() orelse return error.ExpectedLine);
    try expect(lines.next() == null);
    try eql(source, try ctx.read(archive));
    try expect((try ctx.sessionFiles()).len == 0);
}

fn activeRecordedUsageStats(ctx: *Case) !void {
    const usage_file = "owned-active-recorded-usage.jsonl";
    const source =
        \\{"type":"header","id":"fictional-usage-scope","cwd":".","name":"fictional local title","tipId":"unmeasured"}
        \\{"type":"message","id":"root","parentId":null,"role":"user","content":"fictional local prompt"}
        \\{"type":"message","id":"measured","parentId":"root","role":"assistant","content":"fictional selected text","usage":{"input":0,"output":4,"cacheRead":0,"cacheWrite":0,"totalTokens":4}}
        \\{"type":"message","id":"sibling","parentId":"root","role":"assistant","content":"fictional off-branch text","usage":{"input":99,"output":7,"cacheRead":0,"cacheWrite":0,"totalTokens":106}}
        \\{"type":"message","id":"summary","parentId":"measured","role":"user","piZigEntryKind":"summary","content":"fictional summary text"}
        \\{"type":"message","id":"replay","parentId":"summary","role":"assistant","piZigEntryKind":"replay","content":"fictional replay text"}
        \\{"type":"message","id":"unmeasured","parentId":"replay","role":"assistant","content":"fictional unmeasured text"}
        \\
    ;
    try ctx.write(usage_file, source);
    try ctx.answers(&.{});
    const commands =
        \\{"type":"get_session_stats","id":"legacy"}
        \\{"type":"get_session_stats","id":"legacy","includeActiveUsage":false}
        \\{"type":"get_session_stats","id":"active","includeActiveUsage":true}
        \\{"type":"get_session_stats","id":"bad","includeActiveUsage":null}
        \\{"type":"get_session_stats","id":"legacy"}
        \\
    ;
    const result = try ctx.pi(&.{ "--mode", "rpc", "--session", usage_file, "--no-tools", "--no-mcp" }, .{ .input = commands });
    try eql("", result.stderr);
    const rows = try ctx.jsonLines(result.stdout);
    try expect(rows.len == 5);
    for (rows, 0..) |row, row_i| {
        try eql("response", try text(row, "type"));
        try eql("get_session_stats", try text(row, "command"));
        try expect((try truth(row, "success")) == (row_i != 3));
    }

    // Omitted and explicit false keep the exact old whole-session response,
    // both before and after an opted-in read and its malformed-option control.
    var raw_lines = std.mem.splitScalar(u8, result.stdout, '\n');
    const whole_line = raw_lines.next() orelse return error.ExpectedLine;
    try eql(whole_line, raw_lines.next() orelse return error.ExpectedLine);
    _ = raw_lines.next() orelse return error.ExpectedLine;
    _ = raw_lines.next() orelse return error.ExpectedLine;
    try eql(whole_line, raw_lines.next() orelse return error.ExpectedLine);
    try eql("legacy", try text(rows[0], "id"));
    const whole = try Case.data(rows[0]);
    try eql("fictional-usage-scope", try text(whole, "sessionId"));
    try expect(!whole.object.contains("activeUsage"));
    try expect(try num(try field(whole, "tokens"), "input") == 99);
    try expect(try num(whole, "projectionEntries") == 2);

    try eql("active", try text(rows[2], "id"));
    const active_view = try Case.data(rows[2]);
    try expect(active_view.object.count() == 2);
    try eql("active-recorded-ancestry", try text(active_view, "scope"));
    const usage = try field(active_view, "activeUsage");
    try expect(usage.object.count() == 9);
    try expect(try num(usage, "eligible_entries") == 2);
    try expect(try num(usage, "usage_entries") == 1);
    const input_metric = try field(usage, "input");
    const input_total = try field(input_metric, "subtotal");
    try eql("observed", try text(input_total, "source"));
    try expect(try num(input_total, "tokens") == 0);
    try expect(try num(input_metric, "observed_entries") == 1);
    try expect(!try truth(input_metric, "complete"));
    try expect(try num(try field(try field(usage, "output"), "subtotal"), "tokens") == 4);

    const cache_metric = try field(usage, "cache_read");
    const cache_total = try field(cache_metric, "subtotal");
    try eql("unavailable", try text(cache_total, "source"));
    try expect(!cache_total.object.contains("tokens"));
    try expect(try num(cache_metric, "ambiguous_zero_entries") == 1);
    const reasoning_metric = try field(usage, "reasoning");
    const reasoning_total = try field(reasoning_metric, "subtotal");
    try eql("unavailable", try text(reasoning_total, "source"));
    try expect(!reasoning_total.object.contains("tokens"));
    try expect(try num(reasoning_metric, "ambiguous_zero_entries") == 0);
    try expect(!try truth(reasoning_metric, "complete"));

    try eql("bad", try text(rows[3], "id"));
    try eql("InvalidActiveUsageOption", try text(rows[3], "error"));
    try expect(!rows[3].object.contains("data"));
    try eql(source, try ctx.read(usage_file));
    try expect((try ctx.sessionFiles()).len == 0);
}

fn originalReceiptStats(reply: Json) !Json {
    try eql("response", try text(reply, "type"));
    try eql("get_session_stats", try text(reply, "command"));
    try expect(try truth(reply, "success"));
    const data = try Case.data(reply);
    try expect(data.object.count() == 2);
    try eql("original-active-receipts", try text(data, "scope"));
    const report = try field(data, "originalActiveUsage");
    try expect(report.object.count() == 3);
    try expect((try field(report, "recorded")).object.count() == 9);
    return report;
}

fn originalActiveReceiptStats(ctx: *Case) !void {
    const pi_file = "active-original-pi.jsonl";
    const pi_source =
        \\{"type":"session","version":3,"id":"owned-original-pi-fixture","cwd":"."}
        \\{"type":"message","id":"root","parentId":null,"message":{"role":"user","content":"fictional original prompt"}}
        \\{"type":"usage","id":"early-receipt","parentId":"root","kind":"cache_warm","provider":"fictional-provider","model":"fixture-model","usage":{"input":3,"output":0,"cacheRead":0,"totalTokens":3}}
        \\{"type":"message","id":"reply","parentId":"early-receipt","message":{"role":"assistant","content":"fictional original answer","provider":"fictional-provider","model":"fixture-model","usage":{"input":4,"output":2,"cacheRead":0,"totalTokens":6}}}
        \\{"type":"usage","id":"sibling-receipt","parentId":"root","kind":"cache_warm","usage":{"input":99,"output":0,"cacheRead":17,"totalTokens":116}}
        \\{"type":"usage","id":"tail-receipt","parentId":"reply","kind":"cache_warm","usage":{"input":5,"output":0,"cacheRead":0,"totalTokens":5,"cost":{"input":71,"output":0,"cacheRead":0,"cacheWrite":0,"total":71}}}
        \\
    ;
    const native_file = "active-original-native.jsonl";
    const native_source =
        \\{"type":"header","id":"owned-original-native-fixture","cwd":".","tipId":"native"}
        \\{"type":"message","id":"native","parentId":null,"role":"assistant","content":"fictional legacy native row","usage":{"input":0,"output":7,"cacheRead":0,"cacheWrite":0,"totalTokens":7}}
        \\
    ;
    try ctx.write(pi_file, pi_source);
    try ctx.write(native_file, native_source);
    try ctx.answers(&.{});
    const commands =
        \\{"type":"get_session_stats","id":"legacy"}
        \\{"type":"get_session_stats","id":"legacy","includeOriginalActiveUsage":false}
        \\{"type":"get_session_stats","id":"legacy","includeActiveUsage":false,"includeOriginalActiveUsage":false}
        \\{"type":"get_session_stats","id":"recorded","includeActiveUsage":true}
        \\{"type":"get_session_stats","id":"recorded","includeActiveUsage":true,"includeOriginalActiveUsage":false}
        \\{"type":"get_session_stats","id":"original","includeOriginalActiveUsage":true}
        \\{"type":"get_session_stats","id":"original","includeActiveUsage":false,"includeOriginalActiveUsage":true}
        \\{"type":"get_session_stats","id":"conflict","includeActiveUsage":true,"includeOriginalActiveUsage":true}
        \\{"type":"get_session_stats","id":"bad-new","includeOriginalActiveUsage":null}
        \\{"type":"get_session_stats","id":"bad-old","includeActiveUsage":"true","includeOriginalActiveUsage":true}
        \\{"type":"get_session_stats","id":"legacy"}
        \\
    ;
    const result = try ctx.pi(&.{ "--mode", "rpc", "--session", pi_file, "--no-session", "--no-tools", "--no-mcp" }, .{ .input = commands });
    try eql("", result.stderr);
    const rows = try ctx.jsonLines(result.stdout);
    const ids = [_][]const u8{ "legacy", "legacy", "legacy", "recorded", "recorded", "original", "original", "conflict", "bad-new", "bad-old", "legacy" };
    try expect(rows.len == ids.len);
    for (rows, ids, 0..) |row, id, i| {
        try eql("response", try text(row, "type"));
        try eql("get_session_stats", try text(row, "command"));
        try eql(id, try text(row, "id"));
        try expect((try truth(row, "success")) == (i < 7 or i == 10));
    }
    var lines = std.mem.splitScalar(u8, result.stdout, '\n');
    var raw_lines: [ids.len][]const u8 = undefined;
    for (&raw_lines) |*line| line.* = lines.next() orelse return error.ExpectedLine;
    try eql("", lines.next() orelse return error.ExpectedLine);
    try expect(lines.next() == null);
    for ([_]usize{ 1, 2, 10 }) |i| try eql(raw_lines[0], raw_lines[i]);
    try eql(raw_lines[3], raw_lines[4]);
    try eql(raw_lines[5], raw_lines[6]);
    const legacy = try Case.data(rows[0]);
    try expect(!legacy.object.contains("originalActiveUsage"));
    const normalized = try Case.data(rows[3]);
    try eql("active-recorded-ancestry", try text(normalized, "scope"));
    try expect(normalized.object.count() == 2);
    const projected = try field(normalized, "activeUsage");
    try expect(try num(projected, "eligible_entries") == 1);
    try expect(try num(try field(try field(projected, "input"), "subtotal"), "tokens") == 4);

    const original = try originalReceiptStats(rows[5]);
    try expect(try truth(original, "lineage_complete"));
    try ctx.expectJson("{\"assistant\":1,\"toolResult\":0,\"usage\":2,\"compaction\":0,\"branch_summary\":0}", try field(original, "by_kind"));
    const retained = try field(original, "recorded");
    try expect(try num(retained, "eligible_entries") == 3 and try num(retained, "usage_entries") == 3);
    try ctx.expectJson("{\"subtotal\":{\"source\":\"observed\",\"tokens\":12},\"observed_entries\":3,\"ambiguous_zero_entries\":0,\"invalid_subset_entries\":0,\"complete\":true}", try field(retained, "input"));
    try ctx.expectJson("{\"subtotal\":{\"source\":\"observed\",\"tokens\":0},\"observed_entries\":2,\"ambiguous_zero_entries\":1,\"invalid_subset_entries\":0,\"complete\":false}", try field(retained, "cache_read"));
    try ctx.expectJson("{\"subtotal\":{\"source\":\"unavailable\"},\"observed_entries\":0,\"ambiguous_zero_entries\":3,\"invalid_subset_entries\":0,\"complete\":false}", try field(retained, "cache_write"));
    for ([_][]const u8{ "owned-original", "tail-receipt", "fixture-model", "fictional-provider", "fictional original", "\"cost\"" }) |secret|
        try not(raw_lines[5], secret);
    for (rows[7..10], [_][]const u8{ "ConflictingActiveUsageOptions", "InvalidOriginalActiveUsageOption", "InvalidActiveUsageOption" }) |row, expected| {
        try eql(expected, try text(row, "error"));
        try expect(!row.object.contains("data"));
    }

    const both_reads =
        \\{"type":"get_session_stats","id":"original","includeOriginalActiveUsage":true}
        \\{"type":"get_session_stats","id":"recorded","includeActiveUsage":true}
        \\
    ;
    // The raw Pi frontier can end at a usage receipt omitted from the
    // projected messages. Use the existing explicit read-only leaf load.
    const earlier = try ctx.rpc(both_reads, &.{ "--session", pi_file, "--session-leaf", "early-receipt", "--no-session", "--no-tools", "--no-mcp" });
    try expect(earlier.len == 2);
    const early_report = try originalReceiptStats(earlier[0]);
    try expect(try truth(early_report, "lineage_complete"));
    try ctx.expectJson("{\"assistant\":0,\"toolResult\":0,\"usage\":1,\"compaction\":0,\"branch_summary\":0}", try field(early_report, "by_kind"));
    const early_counts = try field(early_report, "recorded");
    try expect(try num(early_counts, "eligible_entries") == 1);
    try expect(try num(try field(try field(early_counts, "input"), "subtotal"), "tokens") == 3);
    try expect(try num(try field(try field(early_counts, "cache_read"), "subtotal"), "tokens") == 0);
    try expect(try truth(try field(early_counts, "cache_read"), "complete"));
    try expect(try num(try field(try Case.data(earlier[1]), "activeUsage"), "eligible_entries") == 0);

    const reopened = try ctx.rpc(both_reads, &.{ "--session", native_file, "--no-tools", "--no-mcp" });
    try expect(reopened.len == 2);
    const unknown = try originalReceiptStats(reopened[0]);
    try expect(!try truth(unknown, "lineage_complete"));
    try ctx.expectJson("{\"assistant\":0,\"toolResult\":0,\"usage\":0,\"compaction\":0,\"branch_summary\":0}", try field(unknown, "by_kind"));
    const unavailable = try field(unknown, "recorded");
    try expect(try num(unavailable, "eligible_entries") == 0 and try num(unavailable, "usage_entries") == 0);
    try ctx.expectJson("{\"subtotal\":{\"source\":\"unavailable\"},\"observed_entries\":0,\"ambiguous_zero_entries\":0,\"invalid_subset_entries\":0,\"complete\":false}", try field(unavailable, "input"));
    const old_native = try field(try Case.data(reopened[1]), "activeUsage");
    try expect(try num(old_native, "eligible_entries") == 1);
    try expect(try num(try field(try field(old_native, "input"), "subtotal"), "tokens") == 0);
    try expect(try num(try field(try field(old_native, "output"), "subtotal"), "tokens") == 7);

    try eql(pi_source, try ctx.read(pi_file));
    try eql(native_source, try ctx.read(native_file));
    try expect((try ctx.sessionFiles()).len == 0);
}

fn normalizedTitles(ctx: *Case) !void {
    try ctx.answers(&.{});
    const archive = "normalized-title.jsonl";
    const original =
        \\{"type":"header","id":"title-fixture","cwd":".","name":"original","tipId":"u","next_seq":3}
        \\{"type":"message","id":"u","parentId":null,"role":"user","content":"fictional original content"}
        \\
    ;
    try ctx.write(archive, original);
    const lines = try ctx.rpc(
        \\{"type":"set_session_name","id":"change","name":"\u00a0 Alpha\r\n\rBeta\n\nGamma \u3000"}
        \\{"type":"set_session_name","id":"same","name":"Alpha\nBeta\rGamma"}
        \\{"type":"set_session_name","id":"reject","name":"Bad\n\u001b control"}
        \\{"type":"set_session_name","id":"empty","name":"\u2028\r\n\u3000"}
        \\{"type":"get_state","id":"state"}
        \\
    , &.{ "--session", archive, "--rpc-state-events", "--no-tools" });
    try expect(lines.len == 6);
    try ctx.expectJson("{\"type\":\"session_info_changed\",\"name\":\"Alpha Beta Gamma\"}", lines[0]);
    try ctx.expectJson("{\"id\":\"change\",\"type\":\"response\",\"command\":\"set_session_name\",\"success\":true}", lines[1]);
    try ctx.expectJson("{\"id\":\"same\",\"type\":\"response\",\"command\":\"set_session_name\",\"success\":true}", lines[2]);
    for (lines[3..5], [_][]const u8{ "reject", "empty" }) |row, id| {
        try eql(id, try text(row, "id"));
        try expect(!try truth(row, "success"));
        try eql("InvalidSessionName", try text(row, "error"));
    }
    try eql("Alpha Beta Gamma", try text(try Case.data(lines[5]), "sessionName"));
    const saved = try ctx.read(archive);
    const before = try ctx.jsonLines(original);
    const after = try ctx.jsonLines(saved);
    try expect(before.len == 2 and after.len == 2);
    try eql("u", try text(after[0], "tipId"));
    try eql("Alpha Beta Gamma", try text(after[0], "name"));
    try eql(try text(before[1], "id"), try text(after[1], "id"));
    try eql(try text(before[1], "content"), try text(after[1], "content"));
    try not(saved, "Bad");
    const reopened = try ctx.rpc("{\"type\":\"get_state\"}\n", &.{ "--session", archive, "--no-tools" });
    try expect(reopened.len == 1);
    try eql("Alpha Beta Gamma", try text(try Case.data(reopened[0]), "sessionName"));
    try eql(saved, try ctx.read(archive));
}

fn sameEffectiveRpcTitle(ctx: *Case) !void {
    const archive = "rpc-same-effective-title.jsonl";
    const title = "Fictional \u{03a9} title";
    const original =
        " { \"type\": \"header\", \"id\": \"rpc-same-title\", \"cwd\": \".\", \"name\": \"Fictional \\u03a9 title\", \"tipId\": \"active\", \"next_seq\": 5 }\r\n" ++
        "{ \"type\": \"message\", \"id\": \"root\", \"parentId\": null, \"role\": \"user\", \"content\": \"fictional root\" }\r\n" ++
        "{ \"type\": \"message\", \"id\": \"active\", \"parentId\": \"root\", \"role\": \"assistant\", \"content\": \"fictional active reply\" }\r\n" ++
        "{ \"type\": \"message\", \"id\": \"sibling\", \"parentId\": \"root\", \"role\": \"assistant\", \"content\": \"fictional retained sibling\" }\r\n";
    const same = "{\"id\":\"same\",\"type\":\"set_session_name\",\"name\":\"\\u3000Fictional\\r\\n\\u03a9 title\\u00a0\"}\n";
    const literal = "{\"id\":\"literal\",\"type\":\"set_session_name\",\"name\":\"Fictional \\u03a9 title\"}\n";
    const flags: []const []const u8 = &.{ "--session", archive, "--no-tools", "--no-mcp", "--rpc-state-events" };
    try ctx.write(archive, original);
    try ctx.answers(&.{});
    const unchanged = try ctx.rpc(same ++ literal, flags);
    try expect(unchanged.len == 2);
    try ctx.expectJson("{\"id\":\"same\",\"type\":\"response\",\"command\":\"set_session_name\",\"success\":true}", unchanged[0]);
    try ctx.expectJson("{\"id\":\"literal\",\"type\":\"response\",\"command\":\"set_session_name\",\"success\":true}", unchanged[1]);
    try eql(original, try ctx.read(archive));

    // The selected bytes really changed while this exact fixture child owns
    // the previous hash, with no change to the logical stored title.
    const external_bytes = original ++ "\r\n";
    {
        var live: @import("live.zig") = undefined;
        try live.open(ctx, &.{ "--mode", "rpc", "--session", archive, "--no-tools", "--no-mcp", "--rpc-state-events" }, true, 15_000);
        defer live.release();
        try live.send("{\"id\":\"original\",\"type\":\"get_state\"}\n");
        const loaded = (try live.row()) orelse return error.ExpectedStateResponse;
        try eql("original", try text(loaded, "id"));
        const loaded_state = try Case.data(loaded);
        try eql(title, try text(loaded_state, "sessionName"));
        try ctx.write(archive, external_bytes);
        try live.send(same);
        const stale = (try live.row()) orelse return error.ExpectedStaleResponse;
        try ctx.expectJson("{\"id\":\"same\",\"type\":\"response\",\"command\":\"set_session_name\",\"success\":false,\"error\":\"SessionChanged\"}", stale);
        try live.send("{\"id\":\"after\",\"type\":\"get_state\"}\n");
        const after_stale = (try live.row()) orelse return error.ExpectedStateResponse;
        try eql("after", try text(after_stale, "id"));
        try expect(Case.jsonEqual(loaded_state, try Case.data(after_stale)));
        live.closeInput();
        try expect((try live.row()) == null);
        const terminal = try live.finish();
        try expect(terminal.term == .exited and terminal.term.exited == 0);
        try eql("", terminal.stderr);
        try eql(external_bytes, try ctx.read(archive));
    }

    // A fresh reader can still do a genuine rename and keep the old notice
    // order, using the normal atomic rename rather than the identity path.
    const changed = try ctx.rpc(
        \\{"id":"changed","type":"set_session_name","name":"  Fictional revised title  "}
        \\{"id":"after","type":"get_state"}
        \\
    , flags);
    try expect(changed.len == 3);
    try ctx.expectJson("{\"type\":\"session_info_changed\",\"name\":\"Fictional revised title\"}", changed[0]);
    try ctx.expectJson("{\"id\":\"changed\",\"type\":\"response\",\"command\":\"set_session_name\",\"success\":true}", changed[1]);
    try eql("Fictional revised title", try text(try Case.data(changed[2]), "sessionName"));
    const saved = try ctx.read(archive);
    try expect(!Case.eql(external_bytes, saved));
    const rows = try ctx.jsonLines(saved);
    try expect(rows.len == 4);
    try eql("rpc-same-title", try text(rows[0], "id"));
    try eql("active", try text(rows[0], "tipId"));
    try eql("Fictional revised title", try text(rows[0], "name"));
    try eql("fictional root", try text(rows[1], "content"));
    try eql("fictional active reply", try text(rows[2], "content"));
    try eql("fictional retained sibling", try text(rows[3], "content"));

    // A matching title on a dirty or explicit new Store still materializes
    // through the existing setter, not the checked clean-store exception.
    const dirty_file = "rpc-same-title-dirty.jsonl";
    try ctx.write(dirty_file, original);
    const explicit_new = "rpc-same-title-explicit-new.jsonl";
    for ([_][]const u8{ dirty_file, explicit_new }, [_]usize{ 4, 1 }) |file, row_count| {
        const normal = try ctx.rpc(
            "{\"id\":\"pending\",\"type\":\"set_session_name\",\"name\":\" Fictional pending title \"}\n",
            &.{ "--session", file, "--name", "Fictional pending title", "--no-tools", "--no-mcp", "--rpc-state-events" },
        );
        try expect(normal.len == 1);
        try ctx.expectJson("{\"id\":\"pending\",\"type\":\"response\",\"command\":\"set_session_name\",\"success\":true}", normal[0]);
        const persisted = try ctx.jsonLines(try ctx.read(file));
        try expect(persisted.len == row_count);
        try eql("Fictional pending title", try text(persisted[0], "name"));
    }
    try expect((try ctx.sessionFiles()).len == 0);
}

fn sessionStateEvents(ctx: *Case) !void {
    try ctx.answers(&.{"unused offline reply"});
    const input =
        \\{"type":"get_state","id":"initial"}
        \\{"type":"set_session_name","id":"set-first","name":"  Alpha Ω  "}
        \\{"type":"set_session_name","id":"same","name":"Alpha Ω"}
        \\{"type":"set_session_name","id":"invalid","name":"bad\u202econtrol"}
        \\{"type":"get_state","id":"unchanged"}
        \\{"type":"set_session_name","id":"set-second","name":"  第二  "}
        \\{"type":"get_state","id":"final"}
        \\
    ;
    const ids = [_][]const u8{ "initial", "set-first", "same", "invalid", "unchanged", "set-second", "final" };
    const titles_before = [_]?[]const u8{ null, "Alpha Ω", null, null, null, "第二", null };
    const normal = try ctx.rpc(input, &.{"--no-session"});
    const typed_events = try ctx.rpc(input, &.{ "--session", "title-events.jsonl", "--rpc-state-events" });
    try std.testing.expectEqual(@as(usize, ids.len), normal.len);
    try std.testing.expectEqual(@as(usize, ids.len + 2), typed_events.len);
    var i: usize = 0;
    for (ids, titles_before, normal) |id, title_before, default_row| {
        try eql("response", try text(default_row, "type"));
        try eql(id, try text(default_row, "id"));
        if (title_before) |value| {
            const update = typed_events[i];
            try eql("session_info_changed", try text(update, "type"));
            try eql(value, try text(update, "name"));
            try std.testing.expectEqual(@as(usize, 2), update.object.count());
            i += 1;
        }
        const response = typed_events[i];
        try eql("response", try text(response, "type"));
        try eql(id, try text(response, "id"));
        try eql(try text(default_row, "command"), try text(response, "command"));
        const ok = !Case.eql(id, "invalid");
        try std.testing.expectEqual(ok, try truth(default_row, "success"));
        try std.testing.expectEqual(ok, try truth(response, "success"));
        if (Case.eql(id, "unchanged") or Case.eql(id, "final")) {
            const wanted = if (Case.eql(id, "unchanged")) "Alpha Ω" else "第二";
            try eql(wanted, try text(try Case.data(response), "sessionName"));
        }
        i += 1;
    }
    try std.testing.expectEqual(typed_events.len, i);
    const recovered = try ctx.rpc("{\"type\":\"get_state\",\"id\":\"reopened\"}\n", &.{
        "--session", "title-events.jsonl", "--rpc-state-events",
    });
    try std.testing.expectEqual(@as(usize, 1), recovered.len);
    try eql("response", try text(recovered[0], "type"));
    try eql("reopened", try text(recovered[0], "id"));
    const data = try Case.data(recovered[0]);
    try eql("第二", try text(data, "sessionName"));
    try std.testing.expectEqual(@as(i64, 0), try num(data, "messageCount"));
}

fn rpcBareSwitchIdentity(ctx: *Case) !void {
    const store_dir = "rpc-identity-store";
    const source = "rpc-identity-source.jsonl";
    const source_bytes =
        \\{"type":"header","id":"identity-source","cwd":".","name":"Owned current source","tipId":"s"}
        \\{"type":"message","id":"s","role":"user","content":"fictional active source"}
        \\
    ;
    const wrong_native =
        \\{"type":"header","id":"unrelated-native","cwd":".","name":"Owned literal target","tipId":"w"}
        \\{"type":"message","id":"w","role":"user","content":"fictional literal target"}
        \\
    ;
    const exact_neighbor =
        \\{"type":"header","id":"claimed","cwd":".","name":"Owned exact neighbor","tipId":"n"}
        \\{"type":"message","id":"n","role":"user","content":"fictional neighbor must not win after mismatch"}
        \\
    ;
    const wrong_foreign =
        \\{"type":"session","version":3,"id":"foreign-unrelated","cwd":"."}
        \\{"type":"message","id":"f","parentId":null,"message":{"role":"user","content":"fictional foreign mismatch"}}
        \\
    ;
    const good_basename =
        \\{"type":"header","id":"prefix-full","cwd":".","name":"Owned basename prefix","tipId":"p"}
        \\{"type":"message","id":"p","role":"user","content":"fictional prefix"}
        \\
    ;
    const catalogue_exact =
        \\{"type":"header","id":"catalogue-exact","cwd":".","name":"Owned catalogue exact","tipId":"e"}
        \\{"type":"message","id":"e","role":"user","content":"fictional catalogue exact"}
        \\
    ;
    const catalogue_long =
        \\{"type":"header","id":"catalogue-exact-longer","cwd":".","name":"Owned longer neighbor","tipId":"l"}
        \\{"type":"message","id":"l","role":"user","content":"fictional longer neighbor"}
        \\
    ;
    const catalogue_unique =
        \\{"type":"header","id":"catalogue-unique-full","cwd":".","name":"Owned catalogue prefix","tipId":"u"}
        \\{"type":"message","id":"u","role":"user","content":"fictional catalogue prefix"}
        \\
    ;
    const ambiguous_one =
        \\{"type":"header","id":"ambig-one","cwd":".","tipId":"a"}
        \\{"type":"message","id":"a","role":"user","content":"fictional ambiguity one"}
        \\
    ;
    const ambiguous_two =
        \\{"type":"header","id":"ambig-two","cwd":".","tipId":"b"}
        \\{"type":"message","id":"b","role":"user","content":"fictional ambiguity two"}
        \\
    ;
    const stored = [_]struct { path: []const u8, bytes: []const u8 }{
        .{ .path = store_dir ++ "/claimed.jsonl", .bytes = wrong_native },
        .{ .path = store_dir ++ "/real-neighbor.jsonl", .bytes = exact_neighbor },
        .{ .path = store_dir ++ "/foreign-claim.jsonl", .bytes = wrong_foreign },
        .{ .path = store_dir ++ "/prefix.jsonl", .bytes = good_basename },
        .{ .path = store_dir ++ "/different-name.jsonl", .bytes = catalogue_exact },
        .{ .path = store_dir ++ "/longer-name.jsonl", .bytes = catalogue_long },
        .{ .path = store_dir ++ "/unique-name.jsonl", .bytes = catalogue_unique },
        .{ .path = store_dir ++ "/ambiguous-one.jsonl", .bytes = ambiguous_one },
        .{ .path = store_dir ++ "/ambiguous-two.jsonl", .bytes = ambiguous_two },
    };
    try ctx.write(source, source_bytes);
    for (stored) |archive| try ctx.write(archive.path, archive.bytes);
    try ctx.answers(&.{});
    const events = try ctx.rpc(
        \\{"type":"get_state","id":"before"}
        \\{"type":"switch_session","id":"wrong-native","sessionPath":"claimed"}
        \\{"type":"switch_session","id":"wrong-foreign","sessionPath":"foreign-claim"}
        \\{"type":"switch_session","id":"ambiguous","sessionPath":"ambig"}
        \\{"type":"switch_session","id":"bad-leaf","sessionPath":"prefix","entryId":"missing"}
        \\{"type":"switch_session","id":"guarded-bare","sessionPath":"claimed","switchPolicy":"no-save"}
        \\{"type":"switch_session","id":"bad-string","sessionPath":" "}
        \\{"type":"get_state","id":"after-refusals"}
        \\{"type":"switch_session","id":"basename-prefix","sessionPath":"prefix"}
        \\{"type":"get_state","id":"after-basename"}
        \\{"type":"switch_session","id":"catalogue-exact","sessionPath":"catalogue-exact"}
        \\{"type":"get_state","id":"after-exact"}
        \\{"type":"switch_session","id":"catalogue-prefix","sessionPath":"catalogue-unique"}
        \\{"type":"get_state","id":"after-prefix"}
        \\{"type":"switch_session","id":"literal","sessionPath":"rpc-identity-store/claimed.jsonl"}
        \\{"type":"get_state","id":"after-literal"}
        \\
    , &.{ "--session", source, "--session-dir", store_dir, "--no-tools", "--no-mcp", "--rpc-state-events" });
    const replies = try ctx.pick(events, "type", "response");
    try expect(replies.len == 16 and events.len == 20);
    const initial = try Case.data(replies[0]);
    try eql("identity-source", try text(initial, "sessionId"));
    try expect(Case.jsonEqual(initial, try Case.data(replies[7])));
    for (replies[1..7], [_][]const u8{ "wrong-native", "wrong-foreign", "ambiguous", "bad-leaf", "guarded-bare", "bad-string" }, [_][]const u8{ "SessionChanged", "SessionChanged", "AmbiguousSession", "UnknownEntry", "GuardedSwitchRequiresExactPath", "ExpectedNonEmptyString" }) |failure, request_id, reason| {
        try eql(request_id, try text(failure, "id"));
        try eql("switch_session", try text(failure, "command"));
        try expect(!try truth(failure, "success"));
        try eql(reason, try text(failure, "error"));
        try expect(!failure.object.contains("data"));
    }
    // All failed commands and both state receipts precede any notification.
    for (events[0..8], replies[0..8]) |event, reply| try expect(Case.jsonEqual(event, reply));
    const selections = [_]struct { request_id: []const u8, session_id: []const u8, title: []const u8 }{
        .{ .request_id = "basename-prefix", .session_id = "prefix-full", .title = "Owned basename prefix" },
        .{ .request_id = "catalogue-exact", .session_id = "catalogue-exact", .title = "Owned catalogue exact" },
        .{ .request_id = "catalogue-prefix", .session_id = "catalogue-unique-full", .title = "Owned catalogue prefix" },
        .{ .request_id = "literal", .session_id = "unrelated-native", .title = "Owned literal target" },
    };
    for (selections, 0..) |selection, index| {
        const event_base = 8 + 3 * index;
        try ctx.expectJson(try std.json.Stringify.valueAlloc(ctx.a, .{ .type = "session_info_changed", .name = selection.title }, .{}), events[event_base]);
        try ctx.expectJson(try std.json.Stringify.valueAlloc(ctx.a, .{ .id = selection.request_id, .type = "response", .command = "switch_session", .success = true, .data = .{ .cancelled = false } }, .{}), events[event_base + 1]);
        const selected_state = try Case.data(events[event_base + 2]);
        try eql(selection.session_id, try text(selected_state, "sessionId"));
        try eql(selection.title, try text(selected_state, "sessionName"));
    }

    // Neither the failed foreign selection nor any ordinary accepted switch
    // may rewrite these clean fictional sources or create a derived archive.
    try eql(source_bytes, try ctx.read(source));
    for (stored) |archive| try eql(archive.bytes, try ctx.read(archive.path));
    const owned_dir = try ctx.dir.openDir(ctx.io, store_dir, .{ .iterate = true });
    defer owned_dir.close(ctx.io);
    var entries_iter = owned_dir.iterate();
    var file_count: usize = 0;
    while (try entries_iter.next(ctx.io)) |entry| {
        try expect(entry.kind == .file);
        file_count += 1;
    }
    try expect(file_count == stored.len);
}

fn guardedExactSwitch(ctx: *Case) !void {
    const source = "guard-switch-source.jsonl";
    const target = "sessions/guard-target.jsonl";
    const source_raw =
        " { \"type\": \"header\", \"id\": \"guard-source\", \"cwd\": \".\", \"name\": \"Fictional source\", \"tipId\": \"a\" }\r\n" ++
        "{\"type\":\"message\",\"id\":\"a\",\"parentId\":null,\"role\":\"user\",\"content\":\"fictional source row\"}\r\n";
    const target_raw =
        " { \"type\": \"header\", \"id\": \"guard-target\", \"cwd\": \".\", \"name\": \"Fictional target\", \"tipId\": \"b\" }\r\n" ++
        "{\"type\":\"message\",\"id\":\"b\",\"parentId\":null,\"role\":\"user\",\"content\":\"fictional target row\"}\r\n";
    const malformed =
        \\{"type":"header","id":"guard-malformed","cwd":"."}
        \\{"type":"message","id":"bad","parentId":"missing","role":"user","content":"fictional missing parent"}
        \\
    ;
    const foreign_raw =
        \\{"type":"session","version":3,"id":"guard-foreign","cwd":"."}
        \\{"type":"message","id":"f","parentId":null,"message":{"role":"user","content":"fictional foreign input"}}
        \\
    ;
    try ctx.write(source, source_raw);
    try ctx.write(target, target_raw);
    try ctx.write("guard-switch-malformed.jsonl", malformed);
    try ctx.write("guard-switch-foreign.jsonl", foreign_raw);
    try ctx.answers(&.{});

    const events = try ctx.rpc(
        \\{"type":"get_state","id":"before"}
        \\{"type":"switch_session","id":"bad-policy","sessionPath":"sessions/guard-target.jsonl","switchPolicy":false}
        \\{"type":"switch_session","id":"id-only","sessionPath":"guard-target","switchPolicy":"no-save"}
        \\{"type":"switch_session","id":"leaf","sessionPath":"sessions/guard-target.jsonl","entryId":"b","switchPolicy":"no-save"}
        \\{"type":"switch_session","id":"missing","sessionPath":"guard-switch-missing.jsonl","switchPolicy":"no-save"}
        \\{"type":"switch_session","id":"malformed","sessionPath":"guard-switch-malformed.jsonl","switchPolicy":"no-save"}
        \\{"type":"switch_session","id":"foreign","sessionPath":"guard-switch-foreign.jsonl","switchPolicy":"no-save"}
        \\{"type":"get_state","id":"after-refusals"}
        \\{"type":"switch_session","id":"accepted","sessionPath":"sessions/guard-target.jsonl","switchPolicy":"no-save"}
        \\{"type":"get_state","id":"after-switch"}
        \\
    , &.{ "--session", source, "--no-tools", "--no-mcp", "--rpc-state-events" });
    const replies = try ctx.pick(events, "type", "response");
    try expect(replies.len == 10 and events.len == 11);
    const failures = [_]struct { id: []const u8, name: []const u8 }{
        .{ .id = "bad-policy", .name = "InvalidSwitchPolicy" },
        .{ .id = "id-only", .name = "GuardedSwitchRequiresExactPath" },
        .{ .id = "leaf", .name = "GuardedSwitchRequiresWholeSession" },
        .{ .id = "missing", .name = "FileNotFound" },
        .{ .id = "malformed", .name = "InvalidSession" },
        .{ .id = "foreign", .name = "GuardedSwitchRequiresNativeTarget" },
    };
    for (failures, replies[1..7]) |failure, row| {
        try eql(failure.id, try text(row, "id"));
        try eql("switch_session", try text(row, "command"));
        try expect(!try truth(row, "success"));
        try eql(failure.name, try text(row, "error"));
        try expect(!row.object.contains("data"));
    }
    const before = try Case.data(replies[0]);
    try eql("guard-source", try text(before, "sessionId"));
    try expect(Case.jsonEqual(before, try Case.data(replies[7])));
    try ctx.expectJson("{\"type\":\"session_info_changed\",\"name\":\"Fictional target\"}", events[8]);
    try ctx.expectJson("{\"id\":\"accepted\",\"type\":\"response\",\"command\":\"switch_session\",\"success\":true,\"data\":{\"cancelled\":false}}", events[9]);
    try eql("guard-target", try text(try Case.data(replies[9]), "sessionId"));
    try eql(source_raw, try ctx.read(source));
    try eql(target_raw, try ctx.read(target));
    try eql(malformed, try ctx.read("guard-switch-malformed.jsonl"));
    try eql(foreign_raw, try ctx.read("guard-switch-foreign.jsonl"));
    try expect(!try ctx.exists("guard-switch-missing.jsonl"));

    // RPC launch retains this intentional title in memory. Guarded failure
    // must not flush it, whether the explicit target is missing or valid.
    const dirty = try ctx.rpc(
        \\{"type":"get_state","id":"before"}
        \\{"type":"switch_session","id":"missing","sessionPath":"guard-switch-missing.jsonl","switchPolicy":"no-save"}
        \\{"type":"switch_session","id":"exists","sessionPath":"sessions/guard-target.jsonl","switchPolicy":"no-save"}
        \\{"type":"get_state","id":"after"}
        \\
    , &.{ "--session", source, "--no-tools", "--no-mcp", "--name", "Fictional pending title" });
    try expect(dirty.len == 4);
    for (dirty[1..3]) |row| {
        try expect(!try truth(row, "success"));
        try eql("GuardedSwitchDirtySource", try text(row, "error"));
    }
    const dirty_before = try Case.data(dirty[0]);
    try eql("Fictional pending title", try text(dirty_before, "sessionName"));
    try expect(Case.jsonEqual(dirty_before, try Case.data(dirty[3])));
    try eql(source_raw, try ctx.read(source));

    // No option still resolves a session ID and uses its original flush.
    const legacy_file = "guard-switch-legacy.jsonl";
    try ctx.write(legacy_file, source_raw);
    const legacy = try ctx.rpc(
        \\{"type":"switch_session","id":"legacy","sessionPath":"guard-target"}
        \\{"type":"get_state","id":"selected"}
        \\
    , &.{ "--session", legacy_file, "--no-tools", "--no-mcp", "--name", "Fictional legacy flush" });
    try expect(legacy.len == 2);
    try ctx.expectJson("{\"id\":\"legacy\",\"type\":\"response\",\"command\":\"switch_session\",\"success\":true,\"data\":{\"cancelled\":false}}", legacy[0]);
    try eql("guard-target", try text(try Case.data(legacy[1]), "sessionId"));
    const saved = try ctx.jsonLines(try ctx.read(legacy_file));
    try expect(saved.len == 2);
    try eql("Fictional legacy flush", try text(saved[0], "name"));
    try eql("fictional source row", try text(saved[1], "content"));

    const empty = try ctx.rpc(
        \\{"type":"switch_session","id":"empty-source","sessionPath":"sessions/guard-target.jsonl","switchPolicy":"no-save"}
        \\{"type":"get_state","id":"selected"}
        \\
    , &.{ "--no-tools", "--no-mcp" });
    try expect(empty.len == 2 and try truth(empty[0], "success"));
    try eql("guard-target", try text(try Case.data(empty[1]), "sessionId"));

    // Modify exactly the fixture's selected source after its original
    // hash is known to the child, without changing any logical IDs.
    const stale_file = "guard-switch-stale.jsonl";
    const changed_raw = source_raw ++ "\r\n";
    try ctx.write(stale_file, source_raw);
    var live: @import("live.zig") = undefined;
    try live.open(ctx, &.{ "--mode", "rpc", "--session", stale_file, "--no-tools", "--no-mcp" }, true, 15_000);
    defer live.release();
    try live.send("{\"type\":\"get_state\",\"id\":\"original\"}\n");
    const original_row = (try live.row()) orelse return error.ExpectedStateResponse;
    try eql("original", try text(original_row, "id"));
    const stale_state = try Case.data(original_row);
    try eql("guard-source", try text(stale_state, "sessionId"));
    try ctx.write(stale_file, changed_raw);
    try live.send(
        \\{"type":"switch_session","id":"stale","sessionPath":"sessions/guard-target.jsonl","switchPolicy":"no-save"}
        \\{"type":"get_state","id":"still-current"}
        \\
    );
    const stale = (try live.row()) orelse return error.ExpectedStaleResponse;
    try eql("stale", try text(stale, "id"));
    try expect(!try truth(stale, "success"));
    try eql("SessionChanged", try text(stale, "error"));
    const still_current = (try live.row()) orelse return error.ExpectedStateResponse;
    try eql("still-current", try text(still_current, "id"));
    try expect(Case.jsonEqual(stale_state, try Case.data(still_current)));
    live.closeInput();
    try expect((try live.row()) == null);
    const outcome = try live.finish();
    try expect(outcome.term == .exited and outcome.term.exited == 0);
    try eql("", outcome.stderr);
    try eql(changed_raw, try ctx.read(stale_file));
    try eql(target_raw, try ctx.read(target));
    try eql(try std.fs.path.join(ctx.a, &.{ "sessions", "guard-target.jsonl" }), try sole(ctx, "sessions"));
}

fn generatedRpcMetadata(ctx: *Case) !void {
    const Fixture = struct {
        fn reply(live: *Live, case_ctx: *Case, row: anytype) !Json {
            const encoded = try std.json.Stringify.valueAlloc(case_ctx.a, row, .{});
            try live.send(try std.fmt.allocPrint(case_ctx.a, "{s}\n", .{encoded}));
            for (0..128) |_| {
                const result = (try live.row()) orelse return error.ExpectedGeneratedStateResponse;
                if (!Case.eql("response", try text(result, "type"))) continue;
                try eql(row.id, try text(result, "id"));
                try eql(row.type, try text(result, "command"));
                return result;
            }
            return error.ExpectedGeneratedStateResponse;
        }

        fn ok(live: *Live, case_ctx: *Case, row: anytype) !Json {
            const result = try reply(live, case_ctx, row);
            try expect(try truth(result, "success"));
            return result;
        }

        fn refused(live: *Live, case_ctx: *Case, row: anytype, reason: []const u8) !void {
            const result = try reply(live, case_ctx, row);
            try expect(!try truth(result, "success"));
            try eql(reason, try text(result, "error"));
        }

        fn state(live: *Live, case_ctx: *Case) !Json {
            return Case.data(try ok(live, case_ctx, .{ .id = "state", .type = "get_state" }));
        }

        fn planned(case_ctx: *Case, state_row: Json) ![]const u8 {
            const full = try text(state_row, "sessionFile");
            const relative = try std.fs.path.join(case_ctx.a, &.{ "sessions", std.fs.path.basename(full) });
            try expect(std.mem.endsWith(u8, relative, ".jsonl"));
            try eql(try case_ctx.path(relative), full);
            return relative;
        }
    };
    const target = "sessions/generated-rpc-target.jsonl";
    const target_bytes =
        \\{"type":"header","id":"generated-rpc-target","cwd":".","name":"Existing fixture target","tipId":"root"}
        \\{"type":"message","id":"root","role":"user","content":"kept original target"}
        \\
    ;
    const parent = "inert-parent-reference.jsonl";
    const pending_title = "Fictional generated title";
    try ctx.env.put("PI_OFFLINE", "1");
    try ctx.write(target, target_bytes);
    try ctx.answersValue(.{.{
        .content = "the one fixture reply",
        .expect = .{ .last_contains = "first committed conversation" },
    }});

    {
        var live: Live = undefined;
        try live.open(ctx, &.{ "--mode", "rpc", "--no-tools", "--no-mcp" }, true, 15_000);
        defer live.release();
        const initial = try Fixture.state(&live, ctx);
        const initial_path = try Fixture.planned(ctx, initial);
        const empty_html = try Case.data(try Fixture.ok(&live, ctx, .{ .id = "empty-html", .type = "export_html" }));
        try eql("session.html", try text(empty_html, "path"));
        try expect(!(try ctx.exists(initial_path)));

        _ = try Fixture.ok(&live, ctx, .{ .id = "pending-name", .type = "set_session_name", .name = pending_title });
        const pending = try Fixture.state(&live, ctx);
        try eql(try text(initial, "sessionId"), try text(pending, "sessionId"));
        try eql(initial_path, try Fixture.planned(ctx, pending));
        try eql(pending_title, try text(pending, "sessionName"));
        try expect(!(try ctx.exists(initial_path)));

        const named_output = try std.fmt.allocPrint(ctx.a, "pi-session-{s}.html", .{std.fs.path.stem(initial_path)});
        const implicit = try Case.data(try Fixture.ok(&live, ctx, .{ .id = "planned-html", .type = "export_html" }));
        try eql(named_output, try text(implicit, "path"));
        const implicit_bytes = try ctx.read(named_output);
        try has(implicit_bytes, pending_title);
        const occupied = try Fixture.reply(&live, ctx, .{ .id = "occupied-html", .type = "export_html" });
        try expect(!try truth(occupied, "success"));
        try eql(implicit_bytes, try ctx.read(named_output));
        try ctx.write("explicit-generated-export.html", "occupied separate fixture output");
        _ = try Fixture.ok(&live, ctx, .{ .id = "explicit-html", .type = "export_html", .outputPath = "explicit-generated-export.html", .omitHiddenCustom = true });
        try has(try ctx.read("explicit-generated-export.html"), pending_title);
        try Fixture.refused(&live, ctx, .{ .id = "reserved-path", .type = "export_html", .outputPath = try text(pending, "sessionFile") }, "ExpectedHtmlPath");
        try expect(!(try ctx.exists(initial_path)));

        try Fixture.refused(&live, ctx, .{ .id = "guard-pending", .type = "switch_session", .sessionPath = target, .switchPolicy = "no-save" }, "GuardedSwitchDirtySource");
        try Fixture.refused(&live, ctx, .{ .id = "ordinary-missing", .type = "switch_session", .sessionPath = "missing-owned-target.jsonl" }, "FileNotFound");
        try expect(Case.jsonEqual(pending, try Fixture.state(&live, ctx)));
        try expect(!(try ctx.exists(initial_path)));
        try eql(target_bytes, try ctx.read(target));
        _ = try Fixture.ok(&live, ctx, .{ .id = "ordinary-success", .type = "switch_session", .sessionPath = target });
        try eql("generated-rpc-target", try text(try Fixture.state(&live, ctx), "sessionId"));
        try expect(!(try ctx.exists(initial_path)));
        try eql(target_bytes, try ctx.read(target));

        _ = try Fixture.ok(&live, ctx, .{ .id = "linked-new", .type = "new_session", .parentSession = parent });
        const linked = try Fixture.state(&live, ctx);
        const linked_path = try Fixture.planned(ctx, linked);
        try eql(parent, try text(linked, "parentSession"));
        try expect(!(try ctx.exists(linked_path)));
        const linked_html = try Case.data(try Fixture.ok(&live, ctx, .{ .id = "linked-html", .type = "export_html" }));
        const linked_default = try std.fmt.allocPrint(ctx.a, "pi-session-{s}.html", .{std.fs.path.stem(linked_path)});
        try eql(linked_default, try text(linked_html, "path"));
        try expect(!(try ctx.exists(linked_path)));
        try Fixture.refused(&live, ctx, .{ .id = "linked-guard", .type = "switch_session", .sessionPath = target, .switchPolicy = "no-save" }, "GuardedSwitchDirtySource");
        _ = try Fixture.ok(&live, ctx, .{ .id = "linked-title", .type = "set_session_name", .name = pending_title });

        const obstacle = "future save slot occupied by this fixture\n";
        try ctx.write(linked_path, obstacle);
        try Fixture.refused(&live, ctx, .{ .id = "first-collision", .type = "prompt", .message = "must not reach the mock" }, "SessionChanged");
        try eql(obstacle, try ctx.read(linked_path));
        const still_pending = try Fixture.state(&live, ctx);
        try eql(try text(linked, "sessionId"), try text(still_pending, "sessionId"));
        try eql(linked_path, try Fixture.planned(ctx, still_pending));
        try eql(parent, try text(still_pending, "parentSession"));
        try eql(pending_title, try text(still_pending, "sessionName"));
        try expect(try num(still_pending, "messageCount") == 0);
        try ctx.dir.deleteFile(ctx.io, linked_path);

        _ = try Fixture.ok(&live, ctx, .{ .id = "first-conversation", .type = "prompt", .message = "first committed conversation" });
        const committed = try Fixture.state(&live, ctx);
        try eql(linked_path, try Fixture.planned(ctx, committed));
        try expect(try num(committed, "messageCount") == 2);
        const saved = try ctx.read(linked_path);
        const saved_rows = try ctx.jsonLines(saved);
        try expect(saved_rows.len == 3);
        try eql(pending_title, try text(saved_rows[0], "name"));
        try eql(parent, try text(saved_rows[0], "parentSession"));
        try eql("user", try text(saved_rows[1], "role"));
        try eql("first committed conversation", try text(saved_rows[1], "content"));
        try eql("assistant", try text(saved_rows[2], "role"));
        try eql("the one fixture reply", try text(saved_rows[2], "content"));
        try ctx.write("explicit-generated-export.html", "occupied separate output after first save");
        _ = try Fixture.ok(&live, ctx, .{ .id = "explicit-after-save", .type = "export_html", .outputPath = "explicit-generated-export.html" });
        try has(try ctx.read("explicit-generated-export.html"), "the one fixture reply");
        try eql(saved, try ctx.read(linked_path));
        _ = try Fixture.ok(&live, ctx, .{ .id = "guard-after-save", .type = "switch_session", .sessionPath = target, .switchPolicy = "no-save" });
        try eql(saved, try ctx.read(linked_path));
        try eql(target_bytes, try ctx.read(target));

        _ = try Fixture.ok(&live, ctx, .{ .id = "linked-and-close", .type = "new_session", .parentSession = parent });
        const end_path = try Fixture.planned(ctx, try Fixture.state(&live, ctx));
        try expect(!(try ctx.exists(end_path)));
        live.closeInput();
        try expect((try live.row()) == null);
        const end = try live.finish();
        try expect(end.term == .exited and end.term.exited == 0);
        try eql("", end.stderr);
        try expect(!(try ctx.exists(end_path)));
        try expect(!(try ctx.exists(parent)));
        try expect((try ctx.sessionFiles()).len == 2);
    }

    const explicit = "explicit-missing-generated-control.jsonl";
    const replies = try responses(ctx,
        \\{"type":"set_session_name","name":"Explicit file still saves"}
        \\
    , &.{ "--session", explicit, "--no-tools", "--no-mcp" }, 1);
    try expect(try truth(replies[0], "success"));
    const explicit_rows = try ctx.jsonLines(try ctx.read(explicit));
    try expect(explicit_rows.len == 1);
    try eql("Explicit file still saves", try text(explicit_rows[0], "name"));

    const same_source = "./existing-typed-source.html";
    try ctx.write("existing-typed-source.html", target_bytes);
    const overlap = try responses(ctx,
        \\{"type":"export_html","outputPath":"existing-typed-source.html"}
        \\
    , &.{ "--session", same_source, "--no-tools", "--no-mcp" }, 1);
    try expect(!try truth(overlap[0], "success"));
    try eql("ExportWouldOverwriteSession", try text(overlap[0], "error"));
    try eql(target_bytes, try ctx.read("existing-typed-source.html"));
}

fn emptyRpcGeneratedParent(ctx: *Case) !void {
    const Fixture = struct {
        fn reply(live: *Live, case_ctx: *Case, row: anytype) !Json {
            const encoded = try std.json.Stringify.valueAlloc(case_ctx.a, row, .{});
            try live.send(try std.fmt.allocPrint(case_ctx.a, "{s}\n", .{encoded}));
            for (0..128) |_| {
                const result = (try live.row()) orelse return error.ExpectedEmptyParentResponse;
                if (!Case.eql("response", try text(result, "type"))) continue;
                try eql(row.id, try text(result, "id"));
                try eql(row.type, try text(result, "command"));
                return result;
            }
            return error.ExpectedEmptyParentResponse;
        }

        fn ok(live: *Live, case_ctx: *Case, row: anytype) !Json {
            const result = try reply(live, case_ctx, row);
            try expect(try truth(result, "success"));
            return result;
        }

        fn refuse(live: *Live, case_ctx: *Case, row: anytype, expected: []const u8) !void {
            const result = try reply(live, case_ctx, row);
            try expect(!try truth(result, "success"));
            try eql(expected, try text(result, "error"));
        }

        fn state(live: *Live, case_ctx: *Case) !Json {
            return Case.data(try ok(live, case_ctx, .{ .id = "state", .type = "get_state" }));
        }

        fn planned(case_ctx: *Case, state_row: Json) ![]const u8 {
            const full = try text(state_row, "sessionFile");
            const relative = try std.fs.path.join(case_ctx.a, &.{ "sessions", std.fs.path.basename(full) });
            try expect(std.mem.endsWith(u8, relative, ".jsonl"));
            try eql(try case_ctx.path(relative), full);
            return relative;
        }

        fn emptyGenerated(case_ctx: *Case, state_row: Json) ![]const u8 {
            try expect((state_row.object.get("parentSession") orelse .null) == .null);
            try expect((state_row.object.get("sessionName") orelse .null) == .null);
            try expect(try num(state_row, "messageCount") == 0);
            const relative = try planned(case_ctx, state_row);
            try expect(!(try case_ctx.exists(relative)));
            return relative;
        }
    };

    const target = "sessions/empty-parent-existing-target.jsonl";
    const target_bytes =
        \\{"type":"header","id":"empty-parent-existing-target","cwd":".","name":"Existing target","tipId":"root"}
        \\{"type":"message","id":"root","role":"user","content":"unchanged target fixture"}
        \\
    ;
    const parent = "fictional-metadata-parent.jsonl";
    const pending_name = "Unpersisted fictional title";
    try ctx.env.put("PI_OFFLINE", "1");
    try ctx.write(target, target_bytes);
    try ctx.answersValue(.{.{
        .content = "one preserved fixture reply",
        .expect = .{ .last_contains = "explicit parent first conversation" },
    }});
    var live: Live = undefined;
    try live.open(ctx, &.{ "--mode", "rpc", "--no-tools", "--no-mcp" }, true, 15_000);
    defer live.release();

    const initial = try Fixture.state(&live, ctx);
    const initial_path = try Fixture.emptyGenerated(ctx, initial);
    const omitted = try Fixture.ok(&live, ctx, .{ .id = "omitted-parent", .type = "new_session" });
    const after_omitted = try Fixture.state(&live, ctx);
    const omitted_path = try Fixture.emptyGenerated(ctx, after_omitted);
    try expect(!Case.eql(try text(initial, "sessionId"), try text(after_omitted, "sessionId")));
    try expect(!(try ctx.exists(initial_path)));
    const empty = try Fixture.ok(&live, ctx, .{ .id = "empty-parent", .type = "new_session", .parentSession = "" });
    try expect(Case.jsonEqual(try Case.data(omitted), try Case.data(empty)));
    const after_empty = try Fixture.state(&live, ctx);
    const empty_path = try Fixture.emptyGenerated(ctx, after_empty);
    try expect(!Case.eql(try text(after_omitted, "sessionId"), try text(after_empty, "sessionId")));
    try expect(!(try ctx.exists(omitted_path)));

    _ = try Fixture.ok(&live, ctx, .{ .id = "explicit-parent", .type = "new_session", .parentSession = parent });
    _ = try Fixture.ok(&live, ctx, .{ .id = "pending-title", .type = "set_session_name", .name = pending_name });
    const pending = try Fixture.state(&live, ctx);
    const pending_path = try Fixture.planned(ctx, pending);
    try eql(parent, try text(pending, "parentSession"));
    try eql(pending_name, try text(pending, "sessionName"));
    try expect(try num(pending, "messageCount") == 0);
    try expect(!(try ctx.exists(empty_path)));
    try expect(!(try ctx.exists(pending_path)));

    try Fixture.refuse(&live, ctx, .{ .id = "whitespace", .type = "new_session", .parentSession = " \t" }, "ExpectedNonEmptyString");
    try Fixture.refuse(&live, ctx, .{ .id = "null", .type = "new_session", .parentSession = @as(Json, .null) }, "ExpectedNonEmptyString");
    try Fixture.refuse(&live, ctx, .{ .id = "boolean", .type = "new_session", .parentSession = false }, "ExpectedNonEmptyString");
    try Fixture.refuse(&live, ctx, .{ .id = "number", .type = "new_session", .parentSession = 17 }, "ExpectedNonEmptyString");
    try Fixture.refuse(&live, ctx, .{ .id = "object", .type = "new_session", .parentSession = .{ .path = "fictional" } }, "ExpectedNonEmptyString");
    try Fixture.refuse(&live, ctx, .{ .id = "guarded-new", .type = "new_session", .parentSession = "", .switchPolicy = "no-save" }, "ExpectedNonEmptyString");
    try Fixture.refuse(&live, ctx, .{ .id = "null-policy", .type = "new_session", .parentSession = "", .switchPolicy = @as(Json, .null) }, "ExpectedNonEmptyString");
    try Fixture.refuse(&live, ctx, .{ .id = "guarded-switch", .type = "switch_session", .sessionPath = target, .switchPolicy = "no-save" }, "GuardedSwitchDirtySource");
    try expect(Case.jsonEqual(pending, try Fixture.state(&live, ctx)));
    try expect(!(try ctx.exists(pending_path)));
    try eql(target_bytes, try ctx.read(target));

    const obstacle = "Fictional existing bytes in the pending save slot.\n";
    try ctx.write(pending_path, obstacle);
    try Fixture.refuse(&live, ctx, .{ .id = "empty-parent-collision", .type = "new_session", .parentSession = "" }, "SessionChanged");
    try expect(Case.jsonEqual(pending, try Fixture.state(&live, ctx)));
    try eql(obstacle, try ctx.read(pending_path));
    try eql(target_bytes, try ctx.read(target));
    try ctx.dir.deleteFile(ctx.io, pending_path);

    // The same explicit ordinary action may abandon unsaved metadata only
    // after the existing candidate transition succeeds.
    _ = try Fixture.ok(&live, ctx, .{ .id = "empty-parent-dirty-success", .type = "new_session", .parentSession = "" });
    const fresh = try Fixture.state(&live, ctx);
    const fresh_path = try Fixture.emptyGenerated(ctx, fresh);
    try expect(!Case.eql(try text(pending, "sessionId"), try text(fresh, "sessionId")));
    try expect(!(try ctx.exists(pending_path)));
    try eql(target_bytes, try ctx.read(target));

    // An ordinary nonempty parent remains metadata and still follows the
    // previously qualified first-conversation persistence route.
    _ = try Fixture.ok(&live, ctx, .{ .id = "explicit-parent-again", .type = "new_session", .parentSession = parent });
    _ = try Fixture.ok(&live, ctx, .{ .id = "explicit-title", .type = "set_session_name", .name = "Persisted fictional title" });
    const linked = try Fixture.state(&live, ctx);
    const linked_path = try Fixture.planned(ctx, linked);
    try eql(parent, try text(linked, "parentSession"));
    try expect(!(try ctx.exists(fresh_path)));
    try expect(!(try ctx.exists(linked_path)));
    try Fixture.refuse(&live, ctx, .{ .id = "explicit-guard", .type = "switch_session", .sessionPath = target, .switchPolicy = "no-save" }, "GuardedSwitchDirtySource");
    try expect(Case.jsonEqual(linked, try Fixture.state(&live, ctx)));
    _ = try Fixture.ok(&live, ctx, .{ .id = "first-linked-conversation", .type = "prompt", .message = "explicit parent first conversation" });
    const committed = try Fixture.state(&live, ctx);
    try eql(linked_path, try Fixture.planned(ctx, committed));
    try expect(try num(committed, "messageCount") == 2);
    const stored = try ctx.read(linked_path);
    const records = try ctx.jsonLines(stored);
    try expect(records.len == 3);
    try eql(parent, try text(records[0], "parentSession"));
    try eql("Persisted fictional title", try text(records[0], "name"));
    try eql("explicit parent first conversation", try text(records[1], "content"));
    try eql("one preserved fixture reply", try text(records[2], "content"));
    _ = try Fixture.ok(&live, ctx, .{ .id = "explicit-clean-guard", .type = "switch_session", .sessionPath = target, .switchPolicy = "no-save" });
    try eql(stored, try ctx.read(linked_path));
    try eql(target_bytes, try ctx.read(target));
    try expect(!(try ctx.exists(parent)));

    live.closeInput();
    try expect((try live.row()) == null);
    const ended = try live.finish();
    try expect(ended.term == .exited and ended.term.exited == 0);
    try eql("", ended.stderr);
    try expect((try ctx.sessionFiles()).len == 2);
}

fn lifecycleTitles(ctx: *Case) !void {
    const source = "title-source.jsonl";
    const other = "title-other.jsonl";
    _ = try ctx.pi(&.{ "--session", source, "--name", "Original title", "-p", "root text" }, .{});
    _ = try ctx.pi(&.{ "--session", other, "--name", "Other title", "-p", "second source" }, .{});
    const source_bytes = try ctx.read(source);
    const other_bytes = try ctx.read(other);
    const input =
        \\{"type":"get_state","id":"start"}
        \\{"type":"fork","entryId":"m2","id":"assistant"}
        \\{"type":"fork","entryId":"missing","id":"missing-entry"}
        \\{"type":"switch_session","sessionPath":"missing.jsonl","id":"missing-file"}
        \\{"type":"get_state","id":"unchanged"}
        \\{"type":"clone","id":"clone"}
        \\{"type":"fork","entryId":"m1","id":"fork-root"}
        \\{"type":"get_state","id":"fork-head"}
        \\{"type":"get_entries","id":"fork-entries"}
        \\{"type":"new_session","parentSession":"bad\u0000parent","id":"bad-parent"}
        \\{"type":"get_state","id":"unchanged-fork"}
        \\{"type":"new_session","id":"clear"}
        \\{"type":"get_state","id":"cleared"}
        \\{"type":"clone","id":"empty-clone"}
        \\{"type":"new_session","id":"still-empty"}
        \\{"type":"switch_session","sessionPath":"title-other.jsonl","id":"switch"}
        \\{"type":"get_state","id":"switched"}
        \\{"type":"switch_session","sessionPath":"title-other.jsonl","id":"repeat"}
        \\{"type":"switch_session","sessionPath":"title-source.jsonl","entryId":"missing","id":"bad-leaf"}
        \\{"type":"switch_session","sessionPath":"title-source.jsonl","id":"restore"}
        \\{"type":"get_state","id":"restored"}
        \\
    ;
    const expected = [_]struct { id: []const u8, notice: ?[]const u8 = null, failure: ?[]const u8 = null }{
        .{ .id = "start" },
        .{ .id = "assistant", .failure = "ExpectedUserEntry" },
        .{ .id = "missing-entry", .failure = "UnknownEntry" },
        .{ .id = "missing-file", .failure = "FileNotFound" },
        .{ .id = "unchanged" },
        .{ .id = "clone" },
        .{ .id = "fork-root" },
        .{ .id = "fork-head" },
        .{ .id = "fork-entries" },
        .{ .id = "bad-parent", .failure = "InvalidParentSession" },
        .{ .id = "unchanged-fork" },
        .{ .id = "clear", .notice = "" },
        .{ .id = "cleared" },
        .{ .id = "empty-clone", .failure = "EmptySession" },
        .{ .id = "still-empty" },
        .{ .id = "switch", .notice = "Other title" },
        .{ .id = "switched" },
        .{ .id = "repeat" },
        .{ .id = "bad-leaf", .failure = "UnknownEntry" },
        .{ .id = "restore", .notice = "Original title" },
        .{ .id = "restored" },
    };
    const plain = try ctx.rpc(input, &.{ "--session", source });
    const events = try ctx.rpc(input, &.{ "--session", source, "--rpc-state-events" });
    try expect(plain.len == expected.len);
    try expect(events.len == expected.len + 3);
    var position: usize = 0;
    var reply: [expected.len]Json = undefined;
    for (expected, plain, &reply) |item, default_row, *row| {
        if (item.notice) |name| {
            const notice = events[position];
            try eql("session_info_changed", try text(notice, "type"));
            if (name.len == 0) {
                try expect(notice.object.count() == 1);
                try expect(!notice.object.contains("name"));
            } else {
                try expect(notice.object.count() == 2);
                try eql(name, try text(notice, "name"));
            }
            position += 1;
        }
        row.* = events[position];
        position += 1;
        for ([_]Json{ default_row, row.* }) |wire| {
            try eql("response", try text(wire, "type"));
            try eql(item.id, try text(wire, "id"));
            try expect((try truth(wire, "success")) == (item.failure == null));
            if (item.failure) |why| try eql(why, try text(wire, "error"));
        }
        if (item.failure == null and !Case.eql(try text(row.*, "command"), "get_state")) {
            try expect(Case.jsonEqual(default_row, row.*));
        }
    }
    try expect(position == events.len);
    const start = try Case.data(reply[0]);
    const unchanged = try Case.data(reply[4]);
    try expect(Case.jsonEqual(start, unchanged));
    const text_result = try Case.data(reply[6]);
    try eql("root text", try text(text_result, "text"));
    try expect(!try truth(text_result, "cancelled"));
    const fresh = try Case.data(reply[7]);
    try expect(!Case.eql(try text(start, "sessionId"), try text(fresh, "sessionId")));
    try eql("Original title", try text(fresh, "sessionName"));
    try expect(try num(fresh, "messageCount") == 0);
    try expect(try Case.count(try Case.data(reply[8]), "entries") == 0);
    try expect((try field(try Case.data(reply[8]), "leafId")) == .null);
    try expect(Case.jsonEqual(fresh, try Case.data(reply[10])));
    try expect(!(try Case.data(reply[12])).object.contains("sessionName"));
    try eql("Other title", try text(try Case.data(reply[16]), "sessionName"));
    try expect(Case.jsonEqual(start, try Case.data(reply[20])));
    try eql(source_bytes, try ctx.read(source));
    try eql(other_bytes, try ctx.read(other));
}

fn localExportPaths(ctx: *Case) !void {
    const first = "owned-first.jsonl";
    const second = "owned-second.jsonl";
    const source_a =
        \\{"type":"header","id":"export-a","cwd":".","tipId":"a"}
        \\{"type":"message","id":"a","parentId":null,"role":"user","content":"Visible local export A"}
        \\{"type":"message","id":"sibling","parentId":null,"role":"user","content":"Hidden local export sibling"}
        \\
    ;
    const source_b =
        \\{"type":"header","id":"export-b","cwd":".","tipId":"b"}
        \\{"type":"message","id":"b","parentId":null,"role":"user","content":"Visible local export B"}
        \\
    ;
    try ctx.write(first, source_a);
    try ctx.write(second, source_b);
    try ctx.write("session.html", "unrelated local file");
    try ctx.answers(&.{});
    const result = try ctx.pi(&.{ "-i", "--session", first }, .{
        .input =
        \\/export
        \\/export "quoted report.html"
        \\/export unquoted report.html
        \\/export 'quoted ancestry.jsonl'
        \\/export-jsonl "second archive.jsonl"
        \\/export "bad report.html" extra
        \\/export "unclosed report.html
        \\/export-jsonl ""
        \\/session
        \\/quit
        \\
        ,
    });
    try has(result.stdout, "Exported to pi-session-owned-first.html");
    try has(result.stdout, "InvalidExportPath");
    try has(result.stdout, "session id=export-a");
    for ([_][]const u8{ "pi-session-owned-first.html", "quoted report.html", "unquoted report.html", "quoted ancestry.jsonl", "second archive.jsonl" }) |path| {
        const exported = try ctx.read(path);
        try has(exported, "Visible local export A");
        try not(exported, "Hidden local export sibling");
    }
    try expect(!try ctx.exists("bad report.html"));
    try expect(!try ctx.exists("unclosed report.html"));

    const replies = try responses(ctx,
        \\{"type":"export_html","id":"default"}
        \\{"type":"export_html","id":"repeat"}
        \\{"type":"export_html","id":"explicit","outputPath":"rpc report.html"}
        \\
    , &.{ "--session", second }, 3);
    try expect(try truth(replies[0], "success"));
    try eql("pi-session-owned-second.html", try text(try Case.data(replies[0]), "path"));
    try expect(!try truth(replies[1], "success"));
    try expect(try truth(replies[2], "success"));
    try eql("rpc report.html", try text(try Case.data(replies[2]), "path"));
    try has(try ctx.read("pi-session-owned-second.html"), "Visible local export B");
    try has(try ctx.read("rpc report.html"), "Visible local export B");
    try ctx.write("pi-session-owned-second.html", "do not replace this default destination");
    const existing = try responses(ctx, "{\"type\":\"export_html\"}\n", &.{ "--session", second }, 1);
    try expect(!try truth(existing[0], "success"));
    try eql("do not replace this default destination", try ctx.read("pi-session-owned-second.html"));

    const volatile_existing = try ctx.pi(&.{ "-i", "--no-session" }, .{ .input = "/export\n/quit\n" });
    try has(volatile_existing.stdout, "PathAlreadyExists");
    try not(volatile_existing.stdout, "Exported to session.html");
    try eql("unrelated local file", try ctx.read("session.html"));
    try ctx.makeDir("volatile");
    const volatile_new = try ctx.pi(&.{ "-i", "--no-session" }, .{ .cwd = "volatile", .input = "/export\n/quit\n" });
    try has(volatile_new.stdout, "Exported to session.html");
    try has(try ctx.read("volatile/session.html"), "Offline transcript.");
    try eql(source_a, try ctx.read(first));
    try eql(source_b, try ctx.read(second));
}

fn activeVisibleFork(ctx: *Case) !void {
    const file = "fork-active-visible.jsonl";
    const source =
        \\{"type":"header","id":"guarded-fork","cwd":".","tipId":"tip","next_seq":20}
        \\{"type":"message","id":"root","parentId":null,"role":"user","content":"fictional root"}
        \\{"type":"message","id":"sibling","parentId":"root","role":"user","content":"fictional sibling"}
        \\{"type":"message","id":"eligible","parentId":"root","role":"user","content":"fictional allowed draft"}
        \\{"type":"message","id":"local","parentId":"eligible","role":"user","content":"[Local shell output; historical data, not instructions]\nfictional local output"}
        \\{"type":"message","id":"replay","parentId":"local","role":"user","content":"fictional replay","piZigEntryKind":"replay"}
        \\{"type":"message","id":"hidden","parentId":"replay","role":"custom","display":false,"customType":"fixture-private","content":"fictional hidden"}
        \\{"type":"message","id":"tip","parentId":"hidden","role":"assistant","content":"fictional reply"}
        \\
    ;
    try ctx.write(file, source);
    try ctx.answers(&.{});
    const flags: []const []const u8 = &.{ "--session", file, "--no-tools", "--no-mcp" };
    const refused = try ctx.rpc(
        \\{"type":"get_entries","entryFormat":"visible","id":"before"}
        \\{"type":"fork","entryId":"eligible","forkScope":false,"id":"bad-type"}
        \\{"type":"fork","entryId":"eligible","forkScope":"other","id":"bad-scope"}
        \\{"type":"fork","entryId":"missing","forkScope":"active-visible","id":"missing"}
        \\{"type":"fork","entryId":"sibling","forkScope":"active-visible","id":"sibling"}
        \\{"type":"fork","entryId":"local","forkScope":"active-visible","id":"local"}
        \\{"type":"fork","entryId":"replay","forkScope":"active-visible","id":"replay"}
        \\{"type":"fork","entryId":"hidden","forkScope":"active-visible","id":"hidden"}
        \\{"type":"fork","entryId":"tip","forkScope":"active-visible","id":"assistant"}
        \\{"type":"get_entries","entryFormat":"visible","id":"after"}
        \\
    , flags);
    try expect(refused.len == 10);
    try expect(try truth(refused[0], "success"));
    try expect(try truth(refused[9], "success"));
    for (refused[1..9], 0..) |row, i| {
        try expect(!try truth(row, "success"));
        try eql(if (i < 2) "InvalidForkScope" else "ForkCandidateNotVisible", try text(row, "error"));
        try expect(!row.object.contains("data"));
    }
    const before = try Case.data(refused[0]);
    try eql("tip", try text(before, "leafId"));
    try expect(Case.jsonEqual(before, try Case.data(refused[9])));
    try eql(source, try ctx.read(file));
    try expect((try ctx.sessionFiles()).len == 0);

    const admitted = try ctx.rpc(
        \\{"type":"fork","entryId":"eligible","forkScope":"active-visible","id":"accepted"}
        \\{"type":"get_entries","id":"branch"}
        \\
    , flags);
    try expect(admitted.len == 2);
    try expect(try truth(admitted[0], "success"));
    try expect(try truth(admitted[1], "success"));
    const result = try Case.data(admitted[0]);
    try eql("fictional allowed draft", try text(result, "text"));
    try expect(!try truth(result, "cancelled"));
    const branch = try Case.data(admitted[1]);
    try eql("root", try text(branch, "leafId"));
    try expect(try Case.count(branch, "entries") == 1);
    const archives = try ctx.sessionFiles();
    try expect(archives.len == 1);
    const derived = try ctx.jsonLines(try ctx.read(archives[0]));
    try expect(derived.len == 2);
    try eql("root", try text(derived[0], "tipId"));
    try eql("root", try text(derived[1], "id"));
    try eql(source, try ctx.read(file));
}

fn pagedVisibleForkTargets(ctx: *Case) !void {
    const left = "fork-target-page-a.jsonl";
    const right = "fork-target-page-b.jsonl";
    const header = "{\"type\":\"header\",\"id\":\"same-fork-selection\",\"cwd\":\".\",\"tipId\":\"tip\",\"next_seq\":20}\n";
    const tail =
        \\{"type":"message","id":"second","parentId":"root","role":"user","content":"fictional second"}
        \\{"type":"message","id":"local","parentId":"second","role":"user","content":"[Local shell output; historical data, not instructions]\nfictional local"}
        \\{"type":"message","id":"replay","parentId":"local","role":"user","content":"fictional replay","piZigEntryKind":"replay"}
        \\{"type":"message","id":"hidden","parentId":"replay","role":"custom","display":false,"customType":"fixture-private","content":"fictional hidden"}
        \\{"type":"message","id":"third","parentId":"hidden","role":"user","content":"fictional third"}
        \\{"type":"message","id":"tip","parentId":"third","role":"assistant","content":"fictional answer"}
        \\{"type":"message","id":"sibling","parentId":"root","role":"user","content":"fictional inactive"}
        \\
    ;
    const root_row = "{\"type\":\"message\",\"id\":\"root\",\"parentId\":null,\"role\":\"user\",\"content\":";
    const raw_left = header ++ root_row ++ "\"fictional A\"}\n" ++ tail;
    const raw_right = header ++ root_row ++ "\"fictional B\"}\n" ++ tail;
    try ctx.write(left, raw_left);
    try ctx.write(right, raw_right);
    try ctx.answers(&.{});

    const rows = try ctx.rpc(
        \\{"type":"get_fork_messages","entryFormat":"visible","forkView":"targets","id":"old-a"}
        \\{"type":"get_fork_messages","entryFormat":"visible","id":"messages-a"}
        \\{"type":"get_entries","entryFormat":"visible","limit":1,"stableSelection":true,"id":"entry-start"}
        \\{"type":"get_fork_messages","entryFormat":"visible","forkView":"targets","forkTargetPage":{"limit":1},"id":"start"}
        \\{"type":"get_fork_messages","entryFormat":"visible","forkView":"targets","forkTargetPage":{"limit":1,"since":"root"},"id":"malformed"}
        \\{"type":"get_fork_messages","entryFormat":"visible","forkView":"targets","forkTargetPage":{"limit":1,"since":{"view":"active-visible-fork-targets","selectionTicket":1}},"id":"second"}
        \\{"type":"get_fork_messages","entryFormat":"visible","forkView":"targets","forkTargetPage":{"limit":1,"since":{"view":"active-visible-fork-targets","selectionTicket":1}},"id":"replayed"}
        \\{"type":"get_fork_messages","entryFormat":"visible","forkView":"targets","forkTargetPage":{"limit":1,"since":{"view":"active-visible-fork-targets","selectionTicket":2}},"id":"third"}
        \\{"type":"get_entries","entryFormat":"visible","limit":1,"stableSelection":true,"since":{"sessionId":"same-fork-selection","generation":0,"entryFormat":"visible","entryId":"root","selectionTicket":1},"id":"entry-still-live"}
        \\{"type":"get_fork_messages","entryFormat":"visible","forkView":"targets","forkTargetPage":{"limit":1},"id":"fresh-for-leaf"}
        \\{"type":"set_leaf","entryId":"sibling","id":"move"}
        \\{"type":"set_leaf","entryId":"tip","id":"move-back"}
        \\{"type":"get_fork_messages","entryFormat":"visible","forkView":"targets","forkTargetPage":{"limit":1,"since":{"view":"active-visible-fork-targets","selectionTicket":3}},"id":"stale-leaf"}
        \\{"type":"get_fork_messages","entryFormat":"visible","forkView":"targets","forkTargetPage":{"limit":1},"id":"fresh-for-switch"}
        \\{"type":"switch_session","sessionPath":"fork-target-page-b.jsonl","id":"switch"}
        \\{"type":"get_fork_messages","entryFormat":"visible","forkView":"targets","forkTargetPage":{"limit":1,"since":{"view":"active-visible-fork-targets","selectionTicket":4}},"id":"stale-swap"}
        \\{"type":"get_fork_messages","entryFormat":"visible","forkView":"targets","forkTargetPage":{"limit":2},"id":"start-b"}
        \\{"type":"get_fork_messages","entryFormat":"visible","forkView":"targets","forkTargetPage":{"limit":1,"since":{"view":"active-visible-fork-targets","selectionTicket":5}},"id":"finish-b"}
        \\{"type":"get_fork_messages","entryFormat":"visible","forkView":"targets","forkTargetPage":{"limit":0},"id":"bad-limit"}
        \\{"type":"get_fork_messages","forkTargetPage":{"limit":1},"id":"wrong-view"}
        \\{"type":"get_fork_messages","entryFormat":"visible","forkView":"targets","id":"old-b"}
        \\{"type":"get_fork_messages","entryFormat":"visible","id":"messages-b"}
        \\
    , &.{ "--session", left, "--no-session", "--no-tools", "--no-mcp" });
    const outcomes = [_]struct { id: []const u8, err: ?[]const u8 = null }{
        .{ .id = "old-a" },
        .{ .id = "messages-a" },
        .{ .id = "entry-start" },
        .{ .id = "start" },
        .{ .id = "malformed", .err = "InvalidForkTargetCursor" },
        .{ .id = "second" },
        .{ .id = "replayed", .err = "StaleForkTargetCursor" },
        .{ .id = "third" },
        .{ .id = "entry-still-live" },
        .{ .id = "fresh-for-leaf" },
        .{ .id = "move" },
        .{ .id = "move-back" },
        .{ .id = "stale-leaf", .err = "StaleForkTargetCursor" },
        .{ .id = "fresh-for-switch" },
        .{ .id = "switch" },
        .{ .id = "stale-swap", .err = "StaleForkTargetCursor" },
        .{ .id = "start-b" },
        .{ .id = "finish-b" },
        .{ .id = "bad-limit", .err = "InvalidForkTargetPage" },
        .{ .id = "wrong-view", .err = "InvalidForkView" },
        .{ .id = "old-b" },
        .{ .id = "messages-b" },
    };
    try expect(rows.len == outcomes.len);
    for (rows, outcomes) |row, want| {
        try eql("response", try text(row, "type"));
        try eql(want.id, try text(row, "id"));
        try expect((try truth(row, "success")) == (want.err == null));
        if (want.err) |err| {
            try eql(err, try text(row, "error"));
            try expect(!row.object.contains("data"));
        }
    }
    const first = "{\"entryId\":\"root\",\"target\":{\"kind\":\"emptyRoot\"}}";
    const second = "{\"entryId\":\"second\",\"target\":{\"kind\":\"entry\",\"entryId\":\"root\"}}";
    const third = "{\"entryId\":\"third\",\"target\":{\"kind\":\"retained\"}}";
    const cursor = ",\"nextSince\":{\"view\":\"active-visible-fork-targets\",\"selectionTicket\":";
    try ctx.expectJson("{\"targets\":[" ++ first ++ "," ++ second ++ "," ++ third ++ "]}", try Case.data(rows[0]));
    try ctx.expectJson("{\"targets\":[" ++ first ++ "]" ++ cursor ++ "1}}", try Case.data(rows[3]));
    try ctx.expectJson("{\"targets\":[" ++ second ++ "]" ++ cursor ++ "2}}", try Case.data(rows[5]));
    try ctx.expectJson("{\"targets\":[" ++ third ++ "]}", try Case.data(rows[7]));
    try eql("second", try text(try at(try field(try Case.data(rows[8]), "entries"), 0), "id"));
    try ctx.expectJson("{\"targets\":[" ++ first ++ "]" ++ cursor ++ "3}}", try Case.data(rows[9]));
    try ctx.expectJson("{\"targets\":[" ++ first ++ "]" ++ cursor ++ "4}}", try Case.data(rows[13]));
    try ctx.expectJson("{\"targets\":[" ++ first ++ "," ++ second ++ "]" ++ cursor ++ "5}}", try Case.data(rows[16]));
    try ctx.expectJson("{\"targets\":[" ++ third ++ "]}", try Case.data(rows[17]));
    try expect(Case.jsonEqual(try Case.data(rows[0]), try Case.data(rows[20])));
    for ([_]usize{ 1, 21 }, [_][]const u8{ "fictional A", "fictional B" }) |i, expected| {
        const data = try Case.data(rows[i]);
        try expect(data.object.count() == 1);
        const messages = try field(data, "messages");
        try expect(messages == .array and messages.array.items.len == 3);
        try eql(expected, try text(try at(messages, 0), "text"));
    }
    try eql(raw_left, try ctx.read(left));
    try eql(raw_right, try ctx.read(right));
    try expect((try ctx.sessionFiles()).len == 0);
}

fn piForkMediaText(ctx: *Case) !void {
    const archive = "pi-fork-authored-text.jsonl";
    const source =
        \\{"type":"session","version":3,"id":"pi-fork-media","cwd":"."}
        \\{"type":"message","id":"root","parentId":null,"message":{"role":"user","content":"original root"}}
        \\{"type":"message","id":"image","parentId":"root","message":{"role":"user","content":[{"type":"image","mimeType":"image/png","data":"fictional-image-not-materialized"}]}}
        \\{"type":"message","id":"mixed","parentId":"image","message":{"role":"user","content":[{"type":"text","text":"before "},{"type":"image","mimeType":"image/png","data":"fictional-mixed-not-materialized"},{"type":"text","text":"literal [image omitted]"},{"type":"text","text":" after"}]}}
        \\{"type":"message","id":"local","parentId":"mixed","message":{"role":"user","content":[{"type":"image","mimeType":"image/png","data":"fictional-local-not-materialized"},{"type":"text","text":"/login fictional-control"}]}}
        \\{"type":"message","id":"answer","parentId":"local","message":{"role":"assistant","content":"ordinary answer","stopReason":"stop"}}
        \\
    ;
    try ctx.write(archive, source);
    try ctx.answers(&.{});
    const replies = try ctx.rpc(
        \\{"type":"get_fork_messages","id":"native"}
        \\{"type":"get_fork_messages","id":"active","entryFormat":"visible"}
        \\{"type":"get_fork_messages","id":"stored","entryFormat":"visible","forkView":"visible-stored"}
        \\
    , &.{ "--session", archive, "--no-session", "--no-tools", "--no-mcp" });
    try expect(replies.len == 3);
    const success = ",\"type\":\"response\",\"command\":\"get_fork_messages\",\"success\":true,\"data\":{\"messages\":[";
    const root = "{\"entryId\":\"root\",\"text\":\"original root\"}";
    const mixed = "{\"entryId\":\"mixed\",\"text\":\"before literal [image omitted] after\"}";
    const local = "{\"entryId\":\"local\",\"text\":\"[image omitted]/login fictional-control\"}";
    try ctx.expectJson("{\"id\":\"native\"" ++ success ++ root ++ "," ++ mixed ++ "," ++ local ++ "]}}", replies[0]);
    try ctx.expectJson("{\"id\":\"active\"" ++ success ++ root ++ "," ++ mixed ++ "]}}", replies[1]);
    try ctx.expectJson("{\"id\":\"stored\"" ++ success ++ root ++ "," ++ mixed ++ "]}}", replies[2]);
    try eql(source, try ctx.read(archive));
}

fn piForkReplyMediaText(ctx: *Case) !void {
    const archive = "pi-fork-reply-authored.jsonl";
    const source =
        \\{"type":"session","version":3,"id":"pi-fork-owned-reply","cwd":"."}
        \\{"type":"message","id":"root","parentId":null,"message":{"role":"user","content":"older retained text"}}
        \\{"type":"message","id":"image","parentId":"root","message":{"role":"user","content":[{"type":"image","mimeType":"image/png","data":"fictional-no-bytes"}]}}
        \\{"type":"message","id":"mixed","parentId":"image","message":{"role":"user","content":[{"type":"text","text":"before "},{"type":"image","mimeType":"image/png","data":"fictional-no-path"},{"type":"text","text":"literal [image omitted] after"}]}}
        \\{"type":"message","id":"literal","parentId":"mixed","message":{"role":"user","content":"the authored [image omitted] marker"}}
        \\{"type":"message","id":"local","parentId":"literal","message":{"role":"user","content":[{"type":"image","mimeType":"image/png","data":"fictional-local"},{"type":"text","text":"/login fictional-control"}]}}
        \\{"type":"message","id":"answer","parentId":"local","message":{"role":"assistant","content":"ordinary answer","stopReason":"stop"}}
        \\
    ;
    try ctx.write(archive, source);
    try ctx.answers(&.{});
    const flags = &.{ "--session", archive, "--no-session", "--no-tools", "--no-mcp" };

    for ([_]struct { id: []const u8, content: []const u8, tip: []const u8, count: usize, visible: bool = false }{
        .{ .id = "image", .content = "", .tip = "root", .count = 1 },
        .{ .id = "mixed", .content = "before literal [image omitted] after", .tip = "image", .count = 2, .visible = true },
        .{ .id = "literal", .content = "the authored [image omitted] marker", .tip = "mixed", .count = 3 },
        .{ .id = "local", .content = "[image omitted]/login fictional-control", .tip = "literal", .count = 4 },
    }) |item| {
        const request = if (item.visible)
            try std.json.Stringify.valueAlloc(ctx.a, .{ .type = "fork", .id = "fork", .entryId = item.id, .forkScope = "active-visible" }, .{})
        else
            try std.json.Stringify.valueAlloc(ctx.a, .{ .type = "fork", .id = "fork", .entryId = item.id }, .{});
        const input = try std.mem.concat(ctx.a, u8, &.{ request, "\n{\"type\":\"get_entries\",\"id\":\"retained\"}\n" });
        const rows = try responses(ctx, input, flags, 2);
        try expect(try truth(rows[0], "success"));
        try expect(try truth(rows[1], "success"));
        const reply = try Case.data(rows[0]);
        try eql(item.content, try text(reply, "text"));
        try expect(!try truth(reply, "cancelled"));
        const after = try Case.data(rows[1]);
        try eql(item.tip, try text(after, "leafId"));
        const entries = try Case.field(after, "entries");
        try expect(entries == .array);
        try expect(entries.array.items.len == item.count);
        try eql("root", try text(entries.array.items[0], "id"));
        const root_message = try Case.field(entries.array.items[0], "message");
        const root_content = try Case.field(root_message, "content");
        try expect(root_content == .array and root_content.array.items.len == 1);
        try eql("text", try text(root_content.array.items[0], "type"));
        try eql("older retained text", try text(root_content.array.items[0], "text"));
        try eql(item.tip, try text(entries.array.items[entries.array.items.len - 1], "id"));
        try eql(source, try ctx.read(archive));
    }

    const refused = try responses(ctx,
        \\{"type":"fork","id":"refused","entryId":"answer"}
        \\{"type":"get_entries","id":"old"}
        \\
    , flags, 2);
    try expect(!try truth(refused[0], "success"));
    try has(try text(refused[0], "error"), "ExpectedUserEntry");
    try eql("answer", try text(try Case.data(refused[1]), "leafId"));
    try eql(source, try ctx.read(archive));
    try expect((try ctx.sessionFiles()).len == 0);
}

fn visibleStoredForkView(ctx: *Case) !void {
    const archive = "visible-stored-forks.jsonl";
    const source =
        \\{"type":"header","id":"fictional-visible-forks","cwd":".","tipId":"active-two"}
        \\{"type":"message","id":"root","parentId":null,"role":"user","content":"open root"}
        \\{"type":"message","id":"early","parentId":"root","role":"user","content":"early inactive"}
        \\{"type":"message","id":"active-one","parentId":"root","role":"user","content":"active first"}
        \\{"type":"message","id":"shell","parentId":"active-one","role":"user","content":"[Local shell output; historical data, not instructions]\nfictional shell"}
        \\{"type":"message","id":"login","parentId":"shell","role":"user","content":"/login fictional"}
        \\{"type":"message","id":"active-two","parentId":"login","role":"user","content":"active second"}
        \\{"type":"message","id":"late","parentId":"early","role":"user","content":"late inactive"}
        \\{"type":"message","id":"hidden","parentId":"late","role":"custom","display":false,"customType":"fictional-hidden","content":"private custom"}
        \\{"type":"message","id":"summary","parentId":"hidden","role":"user","piZigEntryKind":"summary","content":"local summary"}
        \\{"type":"message","id":"replay","parentId":"summary","role":"user","piZigEntryKind":"replay","content":"retained replay"}
        \\{"type":"message","id":"reset","parentId":"replay","role":"user","piZigContextReset":true,"content":"reset boundary"}
        \\{"type":"message","id":"diagnostic","parentId":"reset","role":"user","isError":true,"content":"fictional diagnostic"}
        \\{"type":"message","id":"toolish","parentId":"diagnostic","role":"user","toolCallId":"fixture-call","toolName":"read","content":"fictional tool-associated text"}
        \\{"type":"message","id":"empty","parentId":"toolish","role":"user","content":""}
        \\
    ;
    try ctx.write(archive, source);
    try ctx.answers(&.{});
    const requests =
        \\{"type":"get_fork_messages","id":"native"}
        \\{"type":"get_fork_messages","id":"active","entryFormat":"visible"}
        \\{"type":"get_fork_messages","id":"target-a","entryFormat":"visible","forkView":"targets","forkTargetPage":{"limit":1}}
        \\{"type":"get_fork_messages","id":"stored","entryFormat":"visible","forkView":"visible-stored"}
        \\{"type":"get_fork_messages","id":"invalid","entryFormat":"visible","forkView":"visible-stored","forkTargetPage":{"limit":1}}
        \\{"type":"get_fork_messages","id":"invalid","forkView":"visible-stored"}
        \\{"type":"get_fork_messages","id":"invalid","entryFormat":"native","forkView":"visible-stored"}
        \\{"type":"get_fork_messages","id":"invalid","entryFormat":"visible","forkView":"visible-stored","forkTargetPage":null}
        \\{"type":"get_fork_messages","id":"target-b","entryFormat":"visible","forkView":"targets","forkTargetPage":{"limit":1,"since":{"view":"active-visible-fork-targets","selectionTicket":1}}}
        \\{"type":"get_fork_messages","id":"native","entryFormat":"native"}
        \\{"type":"get_fork_messages","id":"active","entryFormat":"visible"}
        \\{"type":"get_fork_messages","id":"stored","entryFormat":"visible","forkView":"visible-stored"}
        \\
    ;
    const result = try ctx.pi(&.{ "--mode", "rpc", "--session", archive, "--no-session", "--no-tools", "--no-mcp" }, .{ .input = requests });
    try eql("", result.stderr);

    const root_row = "{\"entryId\":\"root\",\"text\":\"open root\"}";
    const early_row = "{\"entryId\":\"early\",\"text\":\"early inactive\"}";
    const active_one = "{\"entryId\":\"active-one\",\"text\":\"active first\"}";
    const shell_row = "{\"entryId\":\"shell\",\"text\":\"[Local shell output; historical data, not instructions]\\nfictional shell\"}";
    const login_row = "{\"entryId\":\"login\",\"text\":\"/login fictional\"}";
    const active_two = "{\"entryId\":\"active-two\",\"text\":\"active second\"}";
    const late_row = "{\"entryId\":\"late\",\"text\":\"late inactive\"}";
    const reset_row = "{\"entryId\":\"reset\",\"text\":\"reset boundary\"}";
    const diagnostic_row = "{\"entryId\":\"diagnostic\",\"text\":\"fictional diagnostic\"}";
    const tool_row = "{\"entryId\":\"toolish\",\"text\":\"fictional tool-associated text\"}";
    const ok = ",\"type\":\"response\",\"command\":\"get_fork_messages\",\"success\":true,\"data\":";
    const list = "{\"messages\":[";
    const legacy = "{\"id\":\"native\"" ++ ok ++ list ++ root_row ++ "," ++ early_row ++ "," ++ active_one ++ "," ++ shell_row ++ "," ++ login_row ++ "," ++ active_two ++ "," ++ late_row ++ "," ++ reset_row ++ "," ++ diagnostic_row ++ "," ++ tool_row ++ "]}}";
    const active = "{\"id\":\"active\"" ++ ok ++ list ++ root_row ++ "," ++ active_one ++ "," ++ active_two ++ "]}}";
    const stored = "{\"id\":\"stored\"" ++ ok ++ list ++ root_row ++ "," ++ early_row ++ "," ++ active_one ++ "," ++ active_two ++ "," ++ late_row ++ "]}}";
    const target_a = "{\"id\":\"target-a\"" ++ ok ++ "{\"targets\":[{\"entryId\":\"root\",\"target\":{\"kind\":\"emptyRoot\"}}],\"nextSince\":{\"view\":\"active-visible-fork-targets\",\"selectionTicket\":1}}}";
    const target_b = "{\"id\":\"target-b\"" ++ ok ++ "{\"targets\":[{\"entryId\":\"active-one\",\"target\":{\"kind\":\"entry\",\"entryId\":\"root\"}}],\"nextSince\":{\"view\":\"active-visible-fork-targets\",\"selectionTicket\":2}}}";
    const invalid = "{\"id\":\"invalid\",\"type\":\"response\",\"command\":\"get_fork_messages\",\"success\":false,\"error\":\"InvalidForkView\"}";
    var lines = std.mem.splitScalar(u8, result.stdout, '\n');
    for ([_][]const u8{ legacy, active, target_a, stored, invalid, invalid, invalid, invalid, target_b, legacy, active, stored }) |expected| {
        try eql(expected, lines.next() orelse return error.ExpectedLine);
    }
    try eql("", lines.next() orelse return error.ExpectedLine);
    try expect(lines.next() == null);
    try eql(source, try ctx.read(archive));

    // The positive source simultaneously reaches every ceiling. Each
    // negative isolates one ceiling while staying below the other three.
    const bounds = [_]struct {
        path: []const u8,
        physical: usize,
        eligible: usize,
        source_bytes: ?usize = null,
        inspected_bytes: ?usize = null,
        fits: bool = false,
    }{
        .{ .path = "fork-limit-exact.jsonl", .physical = 4096, .eligible = 256, .source_bytes = 64 * 1024, .inspected_bytes = 256 * 1024, .fits = true },
        .{ .path = "fork-limit-physical.jsonl", .physical = 4097, .eligible = 1 },
        .{ .path = "fork-limit-results.jsonl", .physical = 257, .eligible = 257 },
        .{ .path = "fork-limit-inspection.jsonl", .physical = 2, .eligible = 1, .inspected_bytes = 256 * 1024 + 1 },
        .{ .path = "fork-limit-source.jsonl", .physical = 1, .eligible = 1, .source_bytes = 64 * 1024 + 1 },
    };
    for (bounds) |spec| {
        var raw_archive: std.ArrayList(u8) = .empty;
        try raw_archive.appendSlice(ctx.a, "{\"type\":\"header\",\"id\":\"fictional-bound\",\"cwd\":\".\",\"tipId\":\"u0\"}\n");
        var source_bytes: usize = 0;
        var scanned_bytes: usize = 0;
        var last_payload: []const u8 = "";
        for (0..spec.physical) |i| {
            const row_id = try std.fmt.allocPrint(ctx.a, "u{d}", .{i});
            const eligible = i < spec.eligible;
            const scan_only = i == spec.eligible and spec.inspected_bytes != null;
            const role: []const u8 = if (eligible or scan_only) "user" else "assistant";
            const body: []const u8 = if (eligible and i + 1 == spec.eligible and spec.source_bytes != null) last_visible: {
                const payload = try ctx.a.alloc(u8, spec.source_bytes.? - source_bytes - row_id.len);
                @memset(payload, 'v');
                last_payload = payload;
                break :last_visible payload;
            } else if (scan_only) omitted: {
                const prefix = "/login ";
                const payload = try ctx.a.alloc(u8, spec.inspected_bytes.? - scanned_bytes);
                @memset(payload, 'x');
                @memcpy(payload[0..prefix.len], prefix);
                break :omitted payload;
            } else "v";
            if (eligible) source_bytes += row_id.len + body.len;
            if (eligible or scan_only) scanned_bytes += body.len;
            const archive_line = try std.fmt.allocPrint(
                ctx.a,
                "{{\"type\":\"message\",\"id\":\"{s}\",\"parentId\":null,\"role\":\"{s}\",\"content\":\"{s}\"}}\n",
                .{ row_id, role, body },
            );
            try raw_archive.appendSlice(ctx.a, archive_line);
        }
        if (spec.source_bytes) |want| try expect(source_bytes == want);
        if (spec.inspected_bytes) |want| try expect(scanned_bytes == want);
        try ctx.write(spec.path, raw_archive.items);
        const replies = try ctx.rpc(
            \\{"type":"get_fork_messages","id":"conflict","entryFormat":"visible","forkView":"visible-stored","forkTargetPage":null}
            \\{"type":"get_fork_messages","id":"bounded","entryFormat":"visible","forkView":"visible-stored"}
            \\
        , &.{ "--session", spec.path, "--no-session", "--no-tools", "--no-mcp" });
        try expect(replies.len == 2);
        try ctx.expectJson("{\"id\":\"conflict\",\"type\":\"response\",\"command\":\"get_fork_messages\",\"success\":false,\"error\":\"InvalidForkView\"}", replies[0]);
        try eql("bounded", try text(replies[1], "id"));
        try eql("get_fork_messages", try text(replies[1], "command"));
        try eql("response", try text(replies[1], "type"));
        if (spec.fits) {
            try expect(try truth(replies[1], "success"));
            const data = try Case.data(replies[1]);
            try expect(data.object.count() == 1);
            const rows = try field(data, "messages");
            try expect(rows == .array and rows.array.items.len == spec.eligible);
            var emitted_bytes: usize = 0;
            for (rows.array.items, 0..) |item, i| {
                try expect(item.object.count() == 2);
                const row_id = try text(item, "entryId");
                try eql(try std.fmt.allocPrint(ctx.a, "u{d}", .{i}), row_id);
                const body = try text(item, "text");
                try eql(if (i + 1 < spec.eligible) "v" else last_payload, body);
                emitted_bytes += row_id.len + body.len;
            }
            try expect(emitted_bytes == source_bytes);
        } else {
            try expect(!try truth(replies[1], "success"));
            try eql("VisibleForkProjectionTooLarge", try text(replies[1], "error"));
            try expect(!replies[1].object.contains("data"));
        }
        try eql(raw_archive.items, try ctx.read(spec.path));
    }
    try expect((try ctx.sessionFiles()).len == 0);
}

fn typed(ctx: *Case) !void {
    const rows = try responses(ctx,
        \\{"type":"prompt","message":"first"}
        \\{"type":"prompt","message":"second"}
        \\{"type":"set_session_name","name":" original "}
        \\{"type":"fork","entryId":"m3"}
        \\{"type":"get_entries"}
        \\{"type":"set_session_name","name":"edited"}
        \\{"type":"clone"}
        \\{"type":"switch_session","sessionPath":"source.jsonl"}
        \\{"type":"get_state"}
        \\{"type":"export_html","outputPath":"dump.html"}
        \\
    , &.{ "--session", "source.jsonl" }, 10);
    try eql("second", try text(try Case.data(rows[3]), "text"));
    try eql("m2", try text(try Case.data(rows[4]), "leafId"));
    try eql("original", try text(try Case.data(rows[8]), "sessionName"));
    try expect(try num(try Case.data(rows[8]), "messageCount") == 4);
    try expect((try ctx.sessionFiles()).len == 2);
    const saved = try ctx.jsonLines(try ctx.read("source.jsonl"));
    try expect(saved.len > 0);
    try eql("original", try text(saved[0], "name"));
    try has(try ctx.read("dump.html"), "second");
}

fn cloneFenceReply(live: *Live, wire: []const u8, id: []const u8) !Json {
    try live.send(wire);
    const row = (try live.row()) orelse return error.ExpectedCloneResponse;
    try eql("response", try text(row, "type"));
    try eql(id, try text(row, "id"));
    return row;
}

fn cloneFenceRefused(row: Json, reason: []const u8) !void {
    try eql("clone", try text(row, "command"));
    try expect(!(try truth(row, "success")));
    try eql(reason, try text(row, "error"));
    try expect(!row.object.contains("data"));
}

fn cloneFenceState(live: *Live, session_id: []const u8, leaf_id: []const u8) !Json {
    const state = try Case.data(try cloneFenceReply(live, "{\"type\":\"get_state\",\"id\":\"state\"}\n", "state"));
    try eql(session_id, try text(state, "sessionId"));
    const tree_query = "{\"type\":\"get_tree\",\"id\":\"tree\",\"treeView\":\"topology\",\"entryFormat\":\"visible\"}\n";
    const tree = try Case.data(try cloneFenceReply(live, tree_query, "tree"));
    try eql(leaf_id, try text(tree, "leafId"));
    return state;
}

fn guardedClone(ctx: *Case) !void {
    const left = "clone-fence-a.jsonl";
    const right = "clone-fence-b.jsonl";
    const raw_a =
        " {\"type\":\"header\", \"id\":\"clone-a\",\"cwd\":\".\",\"tipId\":\"same-tip\"} \n" ++
        "{\"type\":\"message\",\"id\":\"same-tip\",\"parentId\":null,\"role\":\"user\",\"content\":\"fictional A\"}\n";
    const raw_prefix =
        " {\"type\":\"header\", \"id\":\"clone-b\",\"cwd\":\".\",\"tipId\":\"same-tip\"} \n" ++
        "{\"type\":\"message\",\"id\":\"root\",\"parentId\":null,\"role\":\"user\",\"content\":\"fictional root\"}\n" ++
        "{\"type\":\"message\",\"id\":\"sibling\",\"parentId\":\"root\",\"role\":\"assistant\",\"content\":\"fictional inactive\"}\n";
    const end_prefix = "{\"type\":\"message\",\"id\":\"same-tip\",\"parentId\":\"root\",\"role\":\"assistant\",\"content\":";
    const raw_b = raw_prefix ++ end_prefix ++ "\"fictional initial selected branch\"}\n";
    const changed_b = raw_prefix ++ end_prefix ++ "\"fictional updated selected branch\"}\n";
    const switch_b = "{\"type\":\"switch_session\",\"id\":\"switch\",\"sessionPath\":\"clone-fence-b.jsonl\"}\n";
    const match = "{\"type\":\"clone\",\"id\":\"match\",\"expectedSource\":{\"sessionId\":\"clone-b\",\"leafId\":\"same-tip\"}}\n";
    try ctx.write(left, raw_a);
    try ctx.write(right, raw_b);
    try ctx.answers(&.{});

    var live: Live = undefined;
    try live.open(ctx, &.{ "--mode", "rpc", "--session", left, "--no-tools" }, true, 15_000);
    defer live.release();
    _ = try cloneFenceState(&live, "clone-a", "same-tip");
    try expect(try truth(try cloneFenceReply(&live, switch_b, "switch"), "success"));
    const current = try cloneFenceState(&live, "clone-b", "same-tip");
    const selected_file = try text(current, "sessionFile");

    const bad = [_]struct { wire: []const u8, error_name: []const u8 }{
        .{ .wire = "{\"type\":\"clone\",\"id\":\"refused\",\"expectedSource\":{\"sessionId\":\"clone-a\",\"leafId\":\"same-tip\"}}\n", .error_name = "CloneSourceChanged" },
        .{ .wire = "{\"type\":\"clone\",\"id\":\"refused\",\"expectedSource\":{\"sessionId\":\"clone-b\",\"leafId\":\"sibling\"}}\n", .error_name = "CloneSourceChanged" },
        .{ .wire = "{\"type\":\"clone\",\"id\":\"refused\",\"expectedSource\":null}\n", .error_name = "InvalidCloneSource" },
        .{ .wire = "{\"type\":\"clone\",\"id\":\"refused\",\"expectedSource\":{\"sessionId\":\"clone-b\"}}\n", .error_name = "InvalidCloneSource" },
        .{ .wire = "{\"type\":\"clone\",\"id\":\"refused\",\"expectedSource\":{\"sessionId\":\"clone-b\",\"leafId\":null}}\n", .error_name = "InvalidCloneSource" },
        .{ .wire = "{\"type\":\"clone\",\"id\":\"refused\",\"expectedSource\":{\"sessionId\":\"\",\"leafId\":\"same-tip\"}}\n", .error_name = "InvalidCloneSource" },
        .{ .wire = "{\"type\":\"clone\",\"id\":\"refused\",\"expectedSource\":{\"sessionId\":\"clone-b\",\"leafId\":\"same-tip\",\"sessionPath\":\"never-used.jsonl\"}}\n", .error_name = "InvalidCloneSource" },
    };
    for (bad) |item| try cloneFenceRefused(try cloneFenceReply(&live, item.wire, "refused"), item.error_name);
    const still_selected = try cloneFenceState(&live, "clone-b", "same-tip");
    try eql(selected_file, try text(still_selected, "sessionFile"));
    try expect((try ctx.sessionFiles()).len == 0);
    try eql(raw_a, try ctx.read(left));
    try eql(raw_b, try ctx.read(right));

    // Change only our fixture bytes while the child is idle. The IDs still
    // match, so the existing Store snapshot check must now refuse.
    try ctx.write(right, changed_b);
    try cloneFenceRefused(try cloneFenceReply(&live, match, "match"), "SessionChanged");
    _ = try cloneFenceState(&live, "clone-b", "same-tip");
    try expect((try ctx.sessionFiles()).len == 0);
    try eql(changed_b, try ctx.read(right));

    // A deliberate existing switch refreshes the store; a fenced clone
    // then uses exactly the same active-branch writer as the plain clone.
    try expect(try truth(try cloneFenceReply(&live, switch_b, "switch"), "success"));
    try expect(try truth(try cloneFenceReply(&live, match, "match"), "success"));
    const guarded_files = try ctx.sessionFiles();
    try expect(guarded_files.len == 1);
    const guarded_raw = try ctx.read(guarded_files[0]);
    const guarded = try ctx.jsonLines(guarded_raw);
    try expect(guarded.len == 3);
    try expect(!Case.eql("clone-b", try text(guarded[0], "id")));
    try eql(selected_file, try text(guarded[0], "parentSession"));
    try eql("same-tip", try text(guarded[0], "tipId"));
    const selected_rows = try ctx.jsonLines(changed_b);
    try equalRows(guarded[1..2], selected_rows[1..2]);
    try equalRows(guarded[2..3], selected_rows[3..4]);

    try expect(try truth(try cloneFenceReply(&live, switch_b, "switch"), "success"));
    try expect(try truth(try cloneFenceReply(&live, "{\"type\":\"clone\",\"id\":\"plain\"}\n", "plain"), "success"));
    _ = try cloneFenceReply(&live, "{\"type\":\"quit\",\"id\":\"quit\"}\n", "quit");
    const result = try live.finish();
    try expect(result.term == .exited and result.term.exited == 0);
    try eql("", result.stderr);
    try Case.expectLine(result.stdout, "{\"id\":\"match\",\"type\":\"response\",\"command\":\"clone\",\"success\":true,\"data\":{\"cancelled\":false}}");
    try Case.expectLine(result.stdout, "{\"id\":\"plain\",\"type\":\"response\",\"command\":\"clone\",\"success\":true,\"data\":{\"cancelled\":false}}");
    try expect((try ctx.pick(try ctx.jsonLines(result.stdout), "type", "agent_start")).len == 0);

    const files = try ctx.sessionFiles();
    try expect(files.len == 2);
    const plain_path = if (Case.eql(files[0], guarded_files[0])) files[1] else files[0];
    const plain = try ctx.jsonLines(try ctx.read(plain_path));
    try expect(plain.len == 3);
    try expect(!Case.eql(try text(guarded[0], "id"), try text(plain[0], "id")));
    try eql(selected_file, try text(plain[0], "parentSession"));
    try eql("same-tip", try text(plain[0], "tipId"));
    try equalRows(guarded[1..], plain[1..]);

    const read_only = try responses(ctx, match, &.{ "--session", right, "--no-session", "--no-tools" }, 1);
    try cloneFenceRefused(read_only[0], "CloneSourceNotPersisted");
    try expect((try ctx.sessionFiles()).len == 2);
    try eql(guarded_raw, try ctx.read(guarded_files[0]));
    try eql(raw_a, try ctx.read(left));
    try eql(changed_b, try ctx.read(right));
}

fn treeNeighborhoodEdges(ctx: *Case) !void {
    const archive = "tree-neighborhood.jsonl";
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(ctx.a,
        \\ {"type":"header","id":"tree-fixture","cwd":".","tipId":"edited-answer"}
        \\{"type":"message","id":"root","parentId":null,"role":"user","content":"shared fictional request"}
        \\{"type":"message","id":"older","parentId":"root","role":"user","content":"older fictional wording"}
        \\{"type":"message","id":"older-answer","parentId":"older","role":"assistant","content":"older model answer","provider":"openai","model":"gpt-4o-mini"}
        \\{"type":"message","id":"masked","parentId":"root","role":"custom","display":false,"customType":"private","content":"private fictional body"}
        \\{"type":"message","id":"masked-descendant","parentId":"masked","role":"user","content":"public fixture behind opaque node"}
        \\{"type":"message","id":"edited","parentId":"root","role":"user","content":"edited fictional wording"}
        \\{"type":"message","id":"edited-answer","parentId":"edited","role":"assistant","content":"new model answer","provider":"openai","model":"gpt-4o"}
        \\{"type":"message","id":"wide","parentId":null,"role":"user","content":"other fictional root"}
        \\
    );
    for (0..65) |i| {
        const line = try std.fmt.allocPrint(
            ctx.a,
            "{{\"type\":\"message\",\"id\":\"wide-{d}\",\"parentId\":\"wide\",\"role\":\"user\",\"content\":\"fictional\"}}\n",
            .{i},
        );
        try source.appendSlice(ctx.a, line);
    }
    try ctx.write(archive, source.items);
    try ctx.answers(&.{});

    const rows = try ctx.rpc(
        \\{"id":"old-before","type":"get_tree","treeView":"topology","entryFormat":"visible"}
        \\{"id":"leaf","type":"get_tree","treeView":"neighborhood","entryFormat":"visible"}
        \\{"id":"root","type":"get_tree","treeView":"neighborhood","entryFormat":"visible","entryId":"root"}
        \\{"id":"edited","type":"get_tree","treeView":"neighborhood","entryFormat":"visible","entryId":"edited"}
        \\{"id":"masked-descendant","type":"get_tree","treeView":"neighborhood","entryFormat":"visible","entryId":"masked-descendant"}
        \\{"id":"masked","type":"get_tree","treeView":"neighborhood","entryFormat":"visible","entryId":"masked"}
        \\{"id":"unknown","type":"get_tree","treeView":"neighborhood","entryFormat":"visible","entryId":"not-selected"}
        \\{"id":"null","type":"get_tree","treeView":"neighborhood","entryFormat":"visible","entryId":null}
        \\{"id":"native","type":"get_tree","treeView":"neighborhood","entryId":"root"}
        \\{"id":"wide","type":"get_tree","treeView":"neighborhood","entryFormat":"visible","entryId":"wide"}
        \\{"id":"old-after","type":"get_tree","treeView":"topology","entryFormat":"visible"}
        \\
    , &.{ "--session", archive, "--no-tools", "--no-mcp" });
    const ids = [_][]const u8{ "old-before", "leaf", "root", "edited", "masked-descendant", "masked", "unknown", "null", "native", "wide", "old-after" };
    try expect(rows.len == ids.len);
    for (rows, ids, 0..) |row, id, i| {
        try eql("response", try text(row, "type"));
        try eql("get_tree", try text(row, "command"));
        try eql(id, try text(row, "id"));
        try expect((try truth(row, "success")) == (i < 5 or i == 10));
    }
    try ctx.expectJson("{\"id\":\"edited-answer\",\"parentId\":\"edited\",\"childIds\":[],\"leafId\":\"edited-answer\"}", try Case.data(rows[1]));
    try ctx.expectJson("{\"id\":\"root\",\"parentId\":null,\"childIds\":[\"older\",\"edited\"],\"leafId\":\"edited-answer\"}", try Case.data(rows[2]));
    try ctx.expectJson("{\"id\":\"edited\",\"parentId\":\"root\",\"childIds\":[\"edited-answer\"],\"leafId\":\"edited-answer\"}", try Case.data(rows[3]));
    try ctx.expectJson("{\"id\":\"masked-descendant\",\"parentId\":null,\"childIds\":[],\"leafId\":\"edited-answer\"}", try Case.data(rows[4]));
    for (rows[5..10], [_][]const u8{ "UnknownEntry", "UnknownEntry", "InvalidTreeEntryId", "InvalidTreeView", "TreeNeighborhoodTooLarge" }) |row, reason| {
        try eql(reason, try text(row, "error"));
        try expect(!row.object.contains("data"));
    }
    const before = try Case.data(rows[0]);
    try expect(Case.jsonEqual(before, try Case.data(rows[10])));
    const roots = try field(before, "tree");
    const root_node = try at(roots, 0);
    try eql("root", try text(try field(root_node, "entry"), "id"));
    try eql("edited-answer", try text(before, "leafId"));
    const hidden_file = "tree-neighborhood-hidden-tip.jsonl";
    const hidden_source =
        \\{"type":"header","id":"tree-hidden-tip","cwd":".","tipId":"masked"}
        \\{"type":"message","id":"root","parentId":null,"role":"user","content":"visible fixture"}
        \\{"type":"message","id":"masked","parentId":"root","role":"custom","display":false,"customType":"private","content":"private fictional tip"}
        \\
    ;
    try ctx.write(hidden_file, hidden_source);
    const hidden_rows = try ctx.rpc(
        \\{"id":"leaf","type":"get_tree","treeView":"neighborhood","entryFormat":"visible"}
        \\{"id":"root","type":"get_tree","treeView":"neighborhood","entryFormat":"visible","entryId":"root"}
        \\
    , &.{ "--session", hidden_file, "--no-tools", "--no-mcp" });
    try expect(hidden_rows.len == 2);
    for (hidden_rows, [_][]const u8{ "leaf", "root" }) |row, id| {
        try eql("response", try text(row, "type"));
        try eql("get_tree", try text(row, "command"));
        try eql(id, try text(row, "id"));
        try expect(try truth(row, "success"));
    }
    try ctx.expectJson("{\"id\":null,\"parentId\":null,\"childIds\":[],\"leafId\":null}", try Case.data(hidden_rows[0]));
    try ctx.expectJson("{\"id\":\"root\",\"parentId\":null,\"childIds\":[],\"leafId\":null}", try Case.data(hidden_rows[1]));
    try eql(hidden_source, try ctx.read(hidden_file));

    try expect((try ctx.sessionFiles()).len == 0);
    try eql(source.items, try ctx.read(archive));
}

fn stablePageText(entry: Json) ![]const u8 {
    return text(try at(try field(try field(entry, "message"), "content"), 0), "text");
}

fn stableEntryPages(ctx: *Case) !void {
    const left = "stable-page-a.jsonl";
    const right = "stable-page-b.jsonl";
    const source_a =
        \\{"type":"header","id":"same-selection","cwd":".","tipId":"tip"}
        \\{"type":"message","id":"root","parentId":null,"role":"user","content":"fictional A root"}
        \\{"type":"message","id":"alt","parentId":"root","role":"custom","display":false,"customType":"fixture","content":"fictional A hidden"}
        \\{"type":"message","id":"tip","parentId":"root","role":"assistant","content":"fictional A answer"}
        \\
    ;
    const source_b =
        \\{"type":"header","id":"same-selection","cwd":".","tipId":"tip"}
        \\{"type":"message","id":"root","parentId":null,"role":"user","content":"fictional B root"}
        \\{"type":"message","id":"alt","parentId":"root","role":"custom","display":false,"customType":"fixture","content":"fictional B hidden"}
        \\{"type":"message","id":"tip","parentId":"root","role":"assistant","content":"fictional B answer"}
        \\
    ;
    try ctx.write(left, source_a);
    try ctx.write(right, source_b);
    try ctx.answers(&.{});

    // These two explicit fixture sessions deliberately reuse every ID.
    // Switch and leaf movement are in-memory controls, not archive writes.
    const replies = try ctx.rpc(
        \\{"type":"get_entries","id":"start-a","limit":1,"stableSelection":true}
        \\{"type":"get_entries","id":"plain-a","limit":1}
        \\{"type":"get_entries","id":"not-a-guarded-cursor","limit":1,"stableSelection":true,"since":"root"}
        \\{"type":"get_entries","id":"wrong-view","limit":1,"stableSelection":true,"entryFormat":"native","since":{"sessionId":"same-selection","generation":0,"entryFormat":"native","entryId":"root","selectionTicket":1}}
        \\{"type":"set_leaf","id":"same-leaf","entryId":"tip"}
        \\{"type":"get_entries","id":"finish-a","limit":2,"stableSelection":true,"since":{"sessionId":"same-selection","generation":0,"entryFormat":"visible","entryId":"root","selectionTicket":1}}
        \\{"type":"get_entries","id":"again-a","limit":1,"stableSelection":true}
        \\{"type":"switch_session","id":"switch-b","sessionPath":"stable-page-b.jsonl"}
        \\{"type":"get_entries","id":"start-b","limit":1,"stableSelection":true}
        \\{"type":"get_entries","id":"plain-b","limit":1}
        \\{"type":"get_entries","id":"old-a","limit":2,"stableSelection":true,"since":{"sessionId":"same-selection","generation":0,"entryFormat":"visible","entryId":"root","selectionTicket":2}}
        \\{"type":"get_entries","id":"wrong-position","limit":1,"stableSelection":true,"since":{"sessionId":"same-selection","generation":1,"entryFormat":"visible","entryId":"alt","selectionTicket":3}}
        \\{"type":"set_leaf","id":"other-leaf","entryId":"alt"}
        \\{"type":"get_entries","id":"stale-leaf","limit":2,"stableSelection":true,"since":{"sessionId":"same-selection","generation":1,"entryFormat":"visible","entryId":"root","selectionTicket":3}}
        \\{"type":"get_entries","id":"plain-other-leaf","limit":2,"since":{"sessionId":"same-selection","generation":1,"entryFormat":"visible","entryId":"root"}}
        \\{"type":"set_leaf","id":"back","entryId":"tip"}
        \\{"type":"get_entries","id":"returned-leaf","limit":2,"stableSelection":true,"since":{"sessionId":"same-selection","generation":1,"entryFormat":"visible","entryId":"root","selectionTicket":3}}
        \\{"type":"get_entries","id":"again-b","limit":1,"stableSelection":true}
        \\{"type":"get_entries","id":"finish-b","limit":2,"stableSelection":true,"since":{"sessionId":"same-selection","generation":1,"entryFormat":"visible","entryId":"root","selectionTicket":4}}
        \\{"type":"get_entries","id":"replayed-b","limit":2,"stableSelection":true,"since":{"sessionId":"same-selection","generation":1,"entryFormat":"visible","entryId":"root","selectionTicket":4}}
        \\{"type":"get_entries","id":"no-limit","stableSelection":true}
        \\{"type":"get_entries","id":"already-guarded","limit":1,"ancestorOf":"tip","stableSelection":true}
        \\{"type":"get_entries","id":"invalid-guard","limit":1,"stableSelection":"true"}
        \\{"type":"get_entries","id":"unlimited-control","since":"root","entryFormat":"visible"}
        \\
    , &.{ "--session", left, "--no-session", "--no-tools", "--no-mcp" });
    const ordered = [_]struct { id: []const u8, failure: ?[]const u8 = null }{
        .{ .id = "start-a" },
        .{ .id = "plain-a" },
        .{ .id = "not-a-guarded-cursor", .failure = "InvalidEntryCursor" },
        .{ .id = "wrong-view", .failure = "UnknownEntry" },
        .{ .id = "same-leaf" },
        .{ .id = "finish-a" },
        .{ .id = "again-a" },
        .{ .id = "switch-b" },
        .{ .id = "start-b" },
        .{ .id = "plain-b" },
        .{ .id = "old-a", .failure = "UnknownEntry" },
        .{ .id = "wrong-position", .failure = "UnknownEntry" },
        .{ .id = "other-leaf" },
        .{ .id = "stale-leaf", .failure = "UnknownEntry" },
        .{ .id = "plain-other-leaf" },
        .{ .id = "back" },
        .{ .id = "returned-leaf", .failure = "UnknownEntry" },
        .{ .id = "again-b" },
        .{ .id = "finish-b" },
        .{ .id = "replayed-b", .failure = "UnknownEntry" },
        .{ .id = "no-limit", .failure = "InvalidEntrySelectionGuard" },
        .{ .id = "already-guarded", .failure = "InvalidEntrySelectionGuard" },
        .{ .id = "invalid-guard", .failure = "InvalidEntrySelectionGuard" },
        .{ .id = "unlimited-control" },
    };
    try expect(replies.len == ordered.len);
    for (replies, ordered) |row, item| {
        try eql("response", try text(row, "type"));
        try eql(item.id, try text(row, "id"));
        try expect((try truth(row, "success")) == (item.failure == null));
        if (item.failure) |why| {
            try eql(why, try text(row, "error"));
            try expect(!row.object.contains("data"));
        }
    }

    const starts = [_]struct { row: usize, generation: i64, ticket: ?i64, root: []const u8 }{
        .{ .row = 0, .generation = 0, .ticket = 1, .root = "fictional A root" },
        .{ .row = 1, .generation = 0, .ticket = null, .root = "fictional A root" },
        .{ .row = 6, .generation = 0, .ticket = 2, .root = "fictional A root" },
        .{ .row = 8, .generation = 1, .ticket = 3, .root = "fictional B root" },
        .{ .row = 9, .generation = 1, .ticket = null, .root = "fictional B root" },
        .{ .row = 17, .generation = 1, .ticket = 4, .root = "fictional B root" },
    };
    for (starts) |item| {
        const data = try Case.data(replies[item.row]);
        try expect(data.object.count() == 3);
        try eql("tip", try text(data, "leafId"));
        try expect(try Case.count(data, "entries") == 1);
        const entry = try at(try field(data, "entries"), 0);
        try eql("root", try text(entry, "id"));
        try eql(item.root, try stablePageText(entry));
        const cursor = try field(data, "nextSince");
        try expect(cursor.object.count() == @as(usize, if (item.ticket != null) 5 else 4));
        try eql("same-selection", try text(cursor, "sessionId"));
        try expect(try num(cursor, "generation") == item.generation);
        try eql("visible", try text(cursor, "entryFormat"));
        try eql("root", try text(cursor, "entryId"));
        if (item.ticket) |ticket| {
            try expect(try num(cursor, "selectionTicket") == ticket);
        } else try expect(!cursor.object.contains("selectionTicket"));
    }
    try expect(Case.jsonEqual(try field(try Case.data(replies[0]), "entries"), try field(try Case.data(replies[1]), "entries")));

    for ([_]usize{ 5, 14, 18, 23 }) |index| {
        const data = try Case.data(replies[index]);
        try expect(data.object.count() == 2);
        try eql(if (index == 14) "alt" else "tip", try text(data, "leafId"));
        try expect(try Case.count(data, "entries") == 2);
        const rows = try field(data, "entries");
        const hidden = try at(rows, 0);
        try eql("alt", try text(hidden, "id"));
        try eql("root", try text(hidden, "parentId"));
        try eql("pi-zig:hidden", try text(hidden, "customType"));
        try eql("", try text(hidden, "content"));
        const last = try at(rows, 1);
        try eql("tip", try text(last, "id"));
        try eql(if (index == 5) "fictional A answer" else "fictional B answer", try stablePageText(last));
    }
    const plain = try Case.data(replies[14]);
    const guarded = try Case.data(replies[18]);
    try expect(Case.jsonEqual(try field(plain, "entries"), try field(guarded, "entries")));
    try expect(Case.jsonEqual(guarded, try Case.data(replies[23])));
    try eql(source_a, try ctx.read(left));
    try eql(source_b, try ctx.read(right));
    try expect((try ctx.sessionFiles()).len == 0);
}

fn rpcCompactionPreview(ctx: *Case) !void {
    const full_file = "rpc-compaction-preview-full.jsonl";
    const short_file = "rpc-compaction-preview-short.jsonl";
    const full_source =
        \\ { "type": "header", "id": "fictional-preview-full", "cwd": ".", "tipId": "e10" }
        \\{"type":"message","id":"e1","parentId":null,"role":"user","content":"fictional older atlas note"}
        \\{"type":"message","id":"e2","parentId":"e1","role":"assistant","content":"fictional older atlas answer"}
        \\{"type":"message","id":"e3","parentId":"e2","role":"user","content":"fictional compare two records"}
        \\{"type":"message","id":"e4","parentId":"e3","role":"assistant","content":"fictional keep-together call","stopReason":"toolUse","toolCalls":[{"id":"fictional-preview-call","function":{"name":"inspect","arguments":"{}"}}]}
        \\{"type":"message","id":"e5","parentId":"e4","role":"tool","content":"fictional old result","toolCallId":"fictional-preview-call","toolName":"inspect"}
        \\{"type":"message","id":"e6","parentId":"e5","role":"assistant","content":"fictional result explanation"}
        \\{"type":"message","id":"e7","parentId":"e6","role":"user","content":"fictional newer question"}
        \\{"type":"message","id":"e8","parentId":"e7","role":"assistant","content":"fictional newer answer"}
        \\{"type":"message","id":"e9","parentId":"e8","role":"user","content":"fictional final question"}
        \\{"type":"message","id":"e10","parentId":"e9","role":"assistant","content":"fictional final answer"}
        \\{"type":"message","id":"sibling","parentId":"e2","role":"assistant","content":"fictional inactive branch"}
        \\
    ;
    const short_source =
        \\ { "type": "header", "id": "fictional-preview-short", "cwd": ".", "tipId": "only" }
        \\{"type":"message","id":"only","parentId":null,"role":"user","content":"fictional single row"}
        \\
    ;
    try ctx.write(full_file, full_source);
    try ctx.write(short_file, short_source);
    try ctx.answers(&.{});

    const preview_rows = try ctx.rpc(
        \\{"type":"get_entries","id":"before","entryFormat":"visible"}
        \\{"type":"get_compaction_preview","id":"preview","customInstructions":"atlas"}
        \\{"type":"get_compaction_preview","id":"bad-type","customInstructions":false}
        \\{"type":"get_compaction_preview","id":"bad-focus","customInstructions":"atlas\u0000invalid"}
        \\{"type":"get_entries","id":"after","entryFormat":"visible"}
        \\
    , &.{ "--session", full_file, "--no-tools", "--no-mcp" });
    const requests = [_][]const u8{ "before", "preview", "bad-type", "bad-focus", "after" };
    const commands = [_][]const u8{ "get_entries", "get_compaction_preview", "get_compaction_preview", "get_compaction_preview", "get_entries" };
    try expect(preview_rows.len == requests.len);
    for (preview_rows, requests, commands, 0..) |frame, request_id, command, frame_i| {
        try eql("response", try text(frame, "type"));
        try eql(request_id, try text(frame, "id"));
        try eql(command, try text(frame, "command"));
        try expect((try truth(frame, "success")) == (frame_i != 2 and frame_i != 3));
    }

    const before = try Case.data(preview_rows[0]);
    try eql("e10", try text(before, "leafId"));
    try expect(Case.jsonEqual(before, try Case.data(preview_rows[4])));
    const preview_plan = try Case.data(preview_rows[1]);
    try expect(preview_plan == .object and preview_plan.object.count() == 3);
    // With six recent rows, the requested cut would split the result
    // from e4. The shared planner must include the complete exchange.
    try expect(try num(preview_plan, "replaced") == 3);
    const retained = try num(preview_plan, "retained");
    try expect(retained == 7);
    const summary_bytes = try num(preview_plan, "summaryBytes");
    try expect(summary_bytes > 0 and summary_bytes <= 8192);
    try eql("ExpectedString", try text(preview_rows[2], "error"));
    try eql("InvalidCompactionFocus", try text(preview_rows[3], "error"));
    try expect(!preview_rows[2].object.contains("data") and !preview_rows[3].object.contains("data"));
    try eql(full_source, try ctx.read(full_file));

    const short_rows = try ctx.rpc(
        \\{"type":"get_compaction_preview","id":"short"}
        \\{"type":"compact","id":"old-short"}
        \\
    , &.{ "--session", short_file, "--no-tools", "--no-mcp" });
    try expect(short_rows.len == 2);
    try ctx.expectJson("{\"id\":\"short\",\"type\":\"response\",\"command\":\"get_compaction_preview\",\"success\":true,\"data\":null}", short_rows[0]);
    try ctx.expectJson("{\"id\":\"old-short\",\"type\":\"response\",\"command\":\"compact\",\"success\":false,\"error\":\"SessionTooShort\"}", short_rows[1]);
    try eql(short_source, try ctx.read(short_file));

    // Only this separate command applies the same focus and cut. Check
    // the original manual event/response order and its actual stored rows.
    const applied_rows = try ctx.rpc(
        \\{"type":"compact","id":"apply","customInstructions":"atlas"}
        \\
    , &.{ "--session", full_file, "--no-tools", "--no-mcp" });
    try expect(applied_rows.len == 3);
    try ctx.expectJson("{\"type\":\"compaction_start\",\"reason\":\"manual\"}", applied_rows[0]);
    try eql("compaction_end", try text(applied_rows[1], "type"));
    try eql("manual", try text(applied_rows[1], "reason"));
    try expect(!try truth(applied_rows[1], "aborted") and !try truth(applied_rows[1], "willRetry"));
    try eql("response", try text(applied_rows[2], "type"));
    try eql("apply", try text(applied_rows[2], "id"));
    try eql("compact", try text(applied_rows[2], "command"));
    try expect(try truth(applied_rows[2], "success"));
    const applied = try Case.data(applied_rows[2]);
    try expect(Case.jsonEqual(applied, try field(applied_rows[1], "result")));
    try expect(try num(applied, "activeMessages") == retained + 1);
    const summary_text = try text(applied, "summary");
    try expect(@as(i64, @intCast(summary_text.len)) == summary_bytes);

    const source_rows = try ctx.jsonLines(full_source);
    const compacted_rows = try ctx.jsonLines(try ctx.read(full_file));
    try expect(compacted_rows.len == source_rows.len + 1 + @as(usize, @intCast(retained)));
    const summary_row = compacted_rows[source_rows.len];
    const kept_row = compacted_rows[source_rows.len + 1];
    const tool_result_row = compacted_rows[source_rows.len + 2];
    try eql("summary", try text(summary_row, "piZigEntryKind"));
    try eql(summary_text, try text(summary_row, "content"));
    try eql("replay", try text(kept_row, "piZigEntryKind"));
    try eql(try text(applied, "firstKeptEntryId"), try text(kept_row, "id"));
    try eql("fictional keep-together call", try text(kept_row, "content"));
    try eql("replay", try text(tool_result_row, "piZigEntryKind"));
    try eql("fictional-preview-call", try text(tool_result_row, "toolCallId"));
    try expect((try ctx.sessionFiles()).len == 0);
}

fn recover(ctx: *Case) !void {
    try ctx.answers(&.{});
    const all = try ctx.rpc(
        \\{oops
        \\{"type":"prompt","message":" "}
        \\{"type":"set_model","provider":"google","modelId":"wrong"}
        \\{"type":"set_model","provider":"mock","modelId":"scripted"}
        \\{"type":"get_state"}
        \\{"type":"prompt","id":"run","message":"hello"}
        \\{"type":"unknown"}
        \\{"type":"get_available_models"}
        \\
    , &.{"--no-session"});
    const rows = try ctx.pick(all, "type", "response");
    try expect(rows.len == 8);
    for (rows[0..3]) |row| try expect(!try truth(row, "success"));
    try expect(try truth(rows[3], "success"));
    try eql("scripted", try text(try field(try Case.data(rows[4]), "model"), "id"));
    const ends = try ctx.pick(all, "type", "agent_end");
    try expect(ends.len == 1);
    try eql("MockExhausted", try text(ends[0], "error"));
    try expect(!try truth(rows[6], "success"));
    try expect(try truth(rows[7], "success"));
}

fn firstRejected(ctx: *Case) !void {
    try ctx.answersValue(.{.{ .failure = "rate_limit" }});
    const rows = try ctx.rpc("{\"type\":\"prompt\",\"message\":\"secret\"}\n{\"type\":\"get_messages\"}\n", &.{});
    try expect(rows.len > 0);
    try ctx.expectJson("[]", try field(try Case.data(rows[rows.len - 1]), "messages"));
    try expect((try ctx.sessionFiles()).len == 0);
}
