//! Persistence, archive imports, profile precedence and typed RPC recovery.
const std = @import("std");
const Case = @import("case.zig");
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
    .{ "test_auto_save_continue_and_fork_across_processes", continueFork },
    .{ "test_native_backup_restores_all_branches_and_exact_id_without_clobbering", backup },
    .{ "test_foreign_import_preserves_id_but_never_adopts_execution_directory", foreign },
    .{ "test_tree_new_resume_and_clone", cloneTree },
    .{ "test_session_parent_is_metadata_not_an_open_or_share_instruction", parentMeta },
    .{ "test_rpc_trimmed_session_titles_and_visible_assistant_text_are_non_destructive", trimmedNames },
    .{ "test_rpc_opt_in_session_info_reports_effective_titles_without_extra_frames", sessionStateEvents },
    .{ "test_typed_rpc_sessions_are_persistent_and_fork_before_selection", typed },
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
        .input = "first\nsecond\n/tree m2\n/fork\nthird\n/new\nfourth\n/resume source.jsonl\n/clone\n/name copy\n/quit\n",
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
