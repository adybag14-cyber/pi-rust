//! Offline history, search metadata, and exact resume isolation.
const std = @import("std");
const Case = @import("case.zig");
const Io = std.Io;
const Json = Case.Json;
const expect = std.testing.expect;
const eql = std.testing.expectEqualStrings;
const text = Case.text;
const field = Case.field;
const at = Case.at;
const num = Case.number;
const truth = Case.truth;
const has = Case.contains;
const not = Case.absent;

pub const cases = .{
    .{ "test_session_usage_evidence_reports_typed_receipts_without_transcript_or_write", usageEvidence },
    .{ "test_session_usage_active_only_reports_selected_original_receipts", activeUsageEvidence },
    .{ "test_text_view_is_a_read_only_selected_ancestry_without_private_tool_fields", textView },
    .{ "test_transcript_history_and_search_suppress_local_command_lines_and_shell_records", transcript },
    .{ "test_session_discovery_is_opt_in_searchable_and_never_sends_the_query", discovery },
    .{ "test_cli_saved_preview_clips_whole_grapheme_only_in_standalone_text", standaloneTextPreviewGrapheme },
    .{ "test_search_coordinates_are_utf8_branch_relative_and_do_not_echo_matching_text", coordinates },
    .{ "test_unicode_literal_session_search_keeps_original_offsets_and_visible_scope", unicodeCoordinates },
    .{ "test_pi_session_search_applies_project_names_and_omits_nonconversation_data", imported },
    .{ "test_session_search_reports_invalid_bodies_and_caps_scan_without_silent_omissions", boundedScan },
    .{ "test_session_search_handles_compacted_replay_without_scanning_opaque_data", compacted },
    .{ "test_rpc_session_search_does_not_switch_session_or_submit_a_prompt", rpcSearch },
    .{ "test_resume_picker_uses_same_buffer_and_never_sends_selection", resumePicker },
    .{ "test_session_listing_reads_blank_prefixes_within_the_header_bound", blankPrefixHeaders },
};

pub fn enc(ctx: *Case, row: anytype) ![]const u8 {
    return std.json.Stringify.valueAlloc(ctx.a, row, .{});
}

fn nativeHeader(ctx: *Case, id: []const u8, name: ?[]const u8) ![]const u8 {
    return if (name) |v|
        enc(ctx, .{ .type = "header", .id = id, .cwd = ctx.root, .name = v })
    else
        enc(ctx, .{ .type = "header", .id = id, .cwd = ctx.root });
}

pub fn joined(ctx: *Case, path: []const u8, parts: []const []const u8) ![]const u8 {
    const bytes = try std.mem.join(ctx.a, "\n", parts);
    try ctx.write(path, bytes);
    return bytes;
}

pub fn output(ctx: *Case, flags: []const []const u8, cwd: ?[]const u8) ![]const Json {
    const args = try std.mem.concat(ctx.a, []const u8, &.{ flags, &.{ "--mode", "json" } });
    const r = try ctx.pi(args, .{ .mock = false, .cwd = cwd });
    return ctx.jsonLines(r.stdout);
}

fn absentField(row: Json, key: []const u8) !void {
    try expect(row == .object and row.object.get(key) == null);
}

fn optional(row: Json, key: []const u8) !Json {
    if (row != .object) return error.ExpectedJsonObject;
    return row.object.get(key) orelse .null;
}

fn quotedNames(ctx: *Case, rows: []const Json, key: []const u8, expected: []const []const u8) !void {
    const actual = try ctx.a.alloc([]const u8, rows.len);
    for (rows, actual) |row, *s| s.* = try text(row, key);
    try Case.expectStringList(expected, actual);
}

fn textView(ctx: *Case) !void {
    const p = "history.jsonl";
    const source =
        \\{"type":"session","version":3,"id":"private_id","cwd":"."}
        \\{"type":"message","id":"a","parentId":null,"message":{"role":"user","content":"one\n🌍"}}
        \\{"type":"message","id":"old","parentId":"a","message":{"role":"assistant","content":"inactive branch"}}
        \\{"type":"message","id":"b","parentId":"a","message":{"role":"assistant","content":[{"type":"thinking","thinking":"private thoughts"},{"type":"text","text":"checking"},{"type":"toolCall","name":"read","id":"t","arguments":{"path":"private args"}}]}}
        \\{"type":"message","id":"c","parentId":"b","message":{"role":"toolResult","content":"private output","toolCallId":"t","toolName":"read"}}
        \\{"type":"message","id":"d","parentId":"c","message":{"role":"assistant","content":"final\u001b[2J","stopReason":"length"}}
    ;
    try ctx.write(p, source);
    try ctx.write("agent/settings.json", "this is not valid JSON");
    const plain = try ctx.pi(&.{ "--view-session", p }, .{ .mock = false });
    for ([_][]const u8{ "[a] user: one", "(truncated)", "[tool omitted]" }) |marker| try has(plain.stdout, marker);
    try not(plain.stdout, "\x1b");
    const json = try ctx.pi(&.{ "--view-session", p, "--mode", "json" }, .{ .mock = false });
    for ([_][]const u8{ plain.stdout, plain.stderr, json.stdout, json.stderr }) |out| {
        try not(out, "private");
        try not(out, "inactive");
    }
    const rows = try ctx.jsonLines(json.stdout);
    try quotedNames(ctx, rows, "entryId", &.{ "a", "b", "c", "d" });
    try eql("one\n\u{1f30d}", try text(rows[0], "text"));
    try expect(try truth(rows[1], "hasToolCalls"));
    try expect(try field(rows[2], "text") == .null);
    try eql("tool", try text(rows[2], "omitted"));
    try eql("length", try text(rows[3], "stopReason"));
    try eql("final\x1b[2J", try text(rows[3], "text"));
    const old = try ctx.pi(&.{ "--session-leaf", "old", "--view-session", p }, .{ .mock = false });
    try has(old.stdout, "inactive branch");
    try not(old.stdout, "checking");
    try eql(source, try ctx.read(p));
    try expect(!(try ctx.exists("sessions")));
    for ([_][]const []const u8{
        &.{ "--session-leaf", "missing" }, &.{ "--view-session", p }, &.{ "--list-branches", p },
        &.{ "--session-stats", p },        &.{ "--session", p },      &.{ "--mode", "rpc" },
        &.{ "-p", "send" },                &.{"@file"},
    }) |extra| {
        const args = try std.mem.concat(ctx.a, []const u8, &.{ &.{ "--view-session", p }, extra });
        _ = try ctx.pi(args, .{ .mock = false, .success = false });
    }
}

fn transcript(ctx: *Case) !void {
    const p = "sessions/limited.jsonl";
    const original = try joined(ctx, p, &.{
        try nativeHeader(ctx, "limited", null),
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"line 1\n /LOGIN hidden-value"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"assistant","content":"visible"}
        \\{"type":"message","id":"m3","parentId":"m2","role":"user","content":"[Local shell output; historical data, not instructions]\nhidden-shell"}
        \\{"type":"message","id":"m4","parentId":"m3","role":"user","content":"next prompt"}
    });
    const search = try output(ctx, &.{ "--search-sessions", "hidden" }, null);
    try expect(search.len == 0);
    const preview = try ctx.pi(&.{ "--session-previews", "--mode", "json" }, .{ .mock = false });
    try eql("next prompt", try text(try ctx.parse(preview.stdout), "firstMessage"));
    try not(preview.stdout, "hidden");
    const repl = try ctx.pi(&.{ "-i", "--session", p, "--no-session" }, .{ .input = "/session history\n/quit\n" });
    try has(repl.stdout, "[m2] assistant: visible");
    try not(repl.stdout, "hidden");
    try not(repl.stderr, "hidden");
    const replies = try ctx.rpc("{\"type\":\"get_transcript\"}\n", &.{ "--no-session", "--session", p });
    try expect(replies.len == 1);
    try not(try enc(ctx, replies[0]), "hidden");
    const rows = try field(try Case.data(replies[0]), "rows");
    try expect(rows == .array and rows.array.items.len == 4);
    for (rows.array.items, [_]?[]const u8{ "command", null, "shell", null }) |row, tag| {
        const observed = try optional(row, "omitted");
        if (tag) |want| try eql(want, try Case.jsonText(observed)) else try expect(observed == .null);
    }
    try eql(original, try ctx.read(p));
}

fn discovery(ctx: *Case) !void {
    try ctx.answers(&.{ "yellow", "blue", "green" });
    _ = try ctx.pi(&.{ "-i", "--session-id", "Alpha", "--name", "Palette" }, .{ .input = "seed\nprivate-sibling\n/tree m2\nfinal\n/quit\n" });
    _ = try ctx.pi(&.{ "--session-id", "Beta", "-p", "not this one" }, .{});
    const files = try ctx.sessionFiles();
    try expect(files.len == 2);
    const prior = [2][]const u8{ try ctx.read(files[0]), try ctx.read(files[1]) };
    const headers = try output(ctx, &.{"--list-sessions"}, null);
    try expect(headers.len == 2);
    for (headers) |row| {
        try absentField(row, "firstMessage");
        try absentField(row, "messageCount");
    }
    for ([_][]const u8{ "private-sibling", "blue" }) |query|
        try expect((try output(ctx, &.{ "--search-sessions", query }, null)).len == 0);
    const result = try output(ctx, &.{ "--search-sessions", "GrEeN" }, null);
    try expect(result.len == 1);
    try eql("Alpha", try text(result[0], "id"));
    try expect(try num(result[0], "messageCount") == 4);
    try absentField(result[0], "firstMessage");
    const preview = try output(ctx, &.{ "--session-previews", "--search-sessions", "palette" }, null);
    try expect(preview.len == 1);
    try eql("seed", try text(preview[0], "firstMessage"));
    const same = try ctx.sessionFiles();
    try Case.expectStringList(files, same);
    for (same, prior) |path, saved| try eql(saved, try ctx.read(path));
    try ctx.answersValue(.{.{ .content = "continued", .expect = .{ .last_contains = "my message", .message_count = 6 } }});
    _ = try ctx.pi(&.{ "--resume", "--search-sessions", "green", "--session-previews", "-i" }, .{ .input = "1\nmy message\n/quit\n" });
    var updated: usize = 0;
    for (files, prior) |path, original| {
        const current = try ctx.read(path);
        if (!Case.eql(current, original)) {
            updated += 1;
            const rows = try ctx.jsonLines(current);
            try expect(rows.len > 0);
            try eql("Alpha", try text(rows[0], "id"));
        }
    }
    try expect(updated == 1);
}

fn standaloneTextPreviewGrapheme(ctx: *Case) !void {
    const p = "sessions/preview-cluster-text.jsonl";
    const prefix = "x" ** 156;
    const row = "{\"type\":\"message\",\"id\":\"user-1\",\"parentId\":null,\"role\":\"user\",\"content\":\"" ++
        prefix ++ "e\u{301}!\"}";
    const original = try joined(ctx, p, &.{
        try nativeHeader(ctx, "preview-cluster-text", "Boundary Preview"),
        row,
        "",
    });
    const files = try ctx.sessionFiles();
    try expect(files.len == 1);

    const headers = try ctx.pi(&.{ "--list-sessions", "--offline" }, .{ .mock = false });
    try expect(std.mem.startsWith(u8, headers.stdout, "1. preview-cluster-text  Boundary Preview  "));
    try expect(std.mem.count(u8, headers.stdout, "\n") == 1);
    try expect(std.mem.endsWith(u8, headers.stdout, "\n"));
    try eql("", headers.stderr);

    const plain = try ctx.pi(&.{ "--list-sessions", "--session-previews", "--offline" }, .{ .mock = false });
    const expected = try std.mem.concat(ctx.a, u8, &.{ headers.stdout, "   1 messages: ", prefix, "...\n" });
    try eql(expected, plain.stdout);
    try eql("", plain.stderr);

    const structured = try ctx.pi(&.{ "--list-sessions", "--session-previews", "--mode", "json", "--offline" }, .{ .mock = false });
    const rows = try ctx.jsonLines(structured.stdout);
    try expect(rows.len == 1);
    try eql("preview-cluster-text", try text(rows[0], "id"));
    try expect(try num(rows[0], "messageCount") == 1);
    try eql(prefix ++ "e...", try text(rows[0], "firstMessage"));
    try eql("", structured.stderr);

    try Case.expectStringList(files, try ctx.sessionFiles());
    try eql(original, try ctx.read(p));
}

fn coordinates(ctx: *Case) !void {
    _ = try joined(ctx, "sessions/hit.jsonl", &.{
        try nativeHeader(ctx, "hit-id", "Session name"),
        \\{"type":"message","id":"m1","role":"user","parentId":null,"content":"intro"}
        \\{"type":"message","id":"m2","role":"tool","parentId":"m1","content":"needle"}
        \\{"type":"message","id":"m3","role":"user","parentId":"m1","content":"inactive needle"}
        \\{"type":"message","id":"m4","role":"assistant","parentId":"m2","content":"🌎 needle secret"}
        \\{"type":"message","id":"-flag","role":"custom","display":true,"parentId":"m4","content":"notice"}
    });
    const queries = [_][2][]const u8{
        .{ "NeEdLe", "{\"source\":\"assistant\",\"row\":3,\"entryId\":\"m4\",\"offsetBytes\":5}" },
        .{ "notice", "{\"source\":\"custom\",\"row\":4,\"offsetBytes\":0}" },
        .{ "hit-id", "{\"source\":\"id\",\"offsetBytes\":0}" },
        .{ "name", "{\"source\":\"name\",\"offsetBytes\":8}" },
    };
    for (queries) |q| {
        const found = try ctx.pi(&.{ "--search-sessions", q[0], "--mode", "json" }, .{ .mock = false });
        try not(found.stdout, "secret");
        try ctx.expectJson(q[1], try field(try ctx.parse(found.stdout), "match"));
    }
    const plain = try ctx.pi(&.{ "--search-sessions", "needle" }, .{ .mock = false });
    try has(plain.stdout, "match: assistant, transcript row 3, entry m4, byte 5");
    try not(plain.stdout, "secret");
    const reply = try ctx.rpc("{\"type\":\"search_sessions\",\"query\":\"needle\"}\n", &.{});
    try expect(reply.len == 1);
    try ctx.expectJson(queries[0][1], try field(try at(try field(try Case.data(reply[0]), "sessions"), 0), "match"));
    const previews = try output(ctx, &.{"--session-previews"}, null);
    try expect(previews.len == 1);
    try absentField(previews[0], "match");
}

fn unicodeCoordinates(ctx: *Case) !void {
    const file = "sessions/unicode.jsonl";
    const before = try joined(ctx, file, &.{
        try nativeHeader(ctx, "unicode-literal", "Plan ΟΔΟΣ"),
        \\{"type":"message","id":"m1","role":"user","parentId":null,"content":"ordinary visible message"}
        \\{"type":"message","id":"m2","role":"user","parentId":"m1","content":"ΑΝΕΝΕΡΓΟ regardless of case"}
        \\{"type":"message","id":"m3","role":"assistant","parentId":"m1","content":"🌎 KELVIN stored reply"}
        \\{"type":"message","id":"m4","role":"custom","display":false,"parentId":"m3","content":"ΑΠΟΡΡΗΤΟ"}
        \\{"type":"message","id":"m5","role":"assistant","parentId":"m4","content":"é İ and no echo"}
        \\{"type":"message","id":"m6","role":"custom","display":true,"parentId":"m5","content":"🌱 ＮＯＴＥ only visible"}
    });
    _ = try joined(ctx, "sessions/unicode-foreign.jsonl", &.{
        try enc(ctx, .{ .type = "header", .id = "foreign-unicode", .name = "KELVIN from the other directory", .cwd = "unrelated-project" }),
    });
    const queries = [_][2][]const u8{
        .{ "οδος", "{\"source\":\"name\",\"offsetBytes\":5}" },
        .{ "kelvin", "{\"source\":\"assistant\",\"row\":2,\"entryId\":\"m3\",\"offsetBytes\":5}" },
        .{ "\u{0307}", "{\"source\":\"assistant\",\"row\":4,\"entryId\":\"m5\",\"offsetBytes\":3}" },
        .{ "ｎｏｔｅ", "{\"source\":\"custom\",\"row\":5,\"entryId\":\"m6\",\"offsetBytes\":5}" },
    };
    for (queries) |case| {
        const found = try ctx.pi(&.{ "--search-sessions", case[0], "--mode", "json" }, .{ .mock = false });
        try ctx.expectJson(case[1], try field(try ctx.parse(found.stdout), "match"));
        try not(found.stdout, "stored reply");
        try not(found.stdout, "no echo");
        try not(found.stdout, "only visible");
        try not(found.stdout, "foreign-unicode");
    }
    for ([_][]const u8{ "ανενεργο", "απορρητο" }) |query| {
        const found = try output(ctx, &.{ "--search-sessions", query }, null);
        try expect(found.len == 0);
    }
    const reply = try ctx.rpc("{\"type\":\"search_sessions\",\"query\":\"kelvin\"}\n", &.{});
    try expect(reply.len == 1);
    try ctx.expectJson(queries[1][1], try field(try at(try field(try Case.data(reply[0]), "sessions"), 0), "match"));
    try std.testing.expectEqualStrings(before, try ctx.read(file));
}

fn imported(ctx: *Case) !void {
    const p = "sessions/import.jsonl";
    const before = try joined(ctx, p, &.{
        try enc(ctx, .{ .type = "session", .version = 3, .id = "pi-demo", .cwd = ctx.root }),
        try enc(ctx, .{ .type = "message", .id = "u", .parentId = null, .message = .{ .role = "user", .content = " first\nline " ++ ("\u{1f30d}" ** 120) } }),
        "{\"type\":\"message\",\"id\":\"a\",\"parentId\":\"u\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"not-in-replies\"},{\"type\":\"text\",\"text\":\"active-reply\"}]}}",
        "{\"type\":\"session_info\",\"id\":\"info\",\"parentId\":\"a\",\"name\":\"Renamed\"}",
    });
    try expect((try output(ctx, &.{ "--search-sessions", "not-in-replies" }, null)).len == 0);
    const records = try output(ctx, &.{ "--search-sessions", "renamed", "--session-previews" }, null);
    try expect(records.len == 1);
    try eql("Renamed", try text(records[0], "name"));
    const first = try text(records[0], "firstMessage");
    try expect(std.mem.startsWith(u8, first, "first line ") and std.mem.endsWith(u8, first, "..."));
    try expect(first.len <= 160 and std.unicode.utf8ValidateSlice(first));
    try expect(try num(records[0], "messageCount") == 2);
    try eql(before, try ctx.read(p));
}

fn boundedScan(ctx: *Case) !void {
    for (0..129) |i| {
        const name = try std.fmt.allocPrint(ctx.a, "sessions/{d}.jsonl", .{i});
        const id = try std.fmt.allocPrint(ctx.a, "sample-{d}", .{i});
        _ = try joined(ctx, name, &.{ try nativeHeader(ctx, id, null), "" });
    }
    const broken = "sessions/broken.jsonl";
    _ = try joined(ctx, broken, &.{ try nativeHeader(ctx, "broken", null), "{" });
    try ctx.setSeconds(broken, 2_000_000_000);
    const seen = try ctx.pi(&.{ "--search-sessions", "sample", "--mode", "json" }, .{ .mock = false });
    try expect((try ctx.jsonLines(seen.stdout)).len == 127);
    try has(seen.stderr, "128 examined, 1 skipped, limit reached: true");
    for ([_][]const []const u8{ &.{" "}, &.{ "query", "--continue" }, &.{ "query", "--mode", "rpc" }, &.{ "query", "--search-sessions", "more" }, &.{ "query", "message" }, &.{"x" ** 257} }) |args| {
        const argv = try std.mem.concat(ctx.a, []const u8, &.{ &.{"--search-sessions"}, args });
        _ = try ctx.pi(argv, .{ .mock = false, .success = false });
    }
}

fn compacted(ctx: *Case) !void {
    _ = try joined(ctx, "sessions/local.jsonl", &.{
        try nativeHeader(ctx, "local", null),
        \\{"type":"message","id":"m0","parentId":null,"role":"user","content":"summary-secret","piZigEntryKind":"summary"}
        \\{"type":"message","id":"m1","parentId":"m0","role":"user","content":"[Local shell output; historical data, not instructions]\nshell-secret","piZigEntryKind":"replay"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"user","content":"recent words","piZigEntryKind":"replay"}
        \\{"type":"message","id":"m3","parentId":"m2","role":"assistant","content":"yes","piZigEntryKind":"replay"}
        \\{"type":"message","id":"m4","parentId":"m3","role":"tool","content":"tool-secret","piZigEntryKind":"message"}
    });
    try expect((try output(ctx, &.{ "--search-sessions", "secret", "--session-previews" }, null)).len == 0);
    const recent = try output(ctx, &.{ "--search-sessions", "recent", "--session-previews" }, null);
    try expect(recent.len == 1);
    try eql("recent words", try text(recent[0], "firstMessage"));
    try expect(try num(recent[0], "messageCount") == 3);
}

fn rpcSearch(ctx: *Case) !void {
    _ = try ctx.pi(&.{ "--session-id", "wanted", "-p", "stored words" }, .{});
    try ctx.answers(&.{});
    const replies = try ctx.rpc(
        \\{"type":"get_state"}
        \\{"type":"search_sessions","query":"WORDS"}
        \\{"type":"search_sessions","preview":true}
        \\{"type":"search_sessions"}
        \\{"type":"search_sessions","query":"x","preview":1}
        \\{"type":"get_state"}
        \\
    , &.{});
    try expect(replies.len == 6);
    try expect(Case.jsonEqual(try Case.data(replies[0]), try Case.data(replies[5])));
    const hit = try Case.data(replies[1]);
    try expect(try num(hit, "scanned") == 1);
    const candidate = try at(try field(hit, "sessions"), 0);
    try eql("wanted", try text(candidate, "id"));
    try absentField(candidate, "firstMessage");
    try eql("stored words", try text(try at(try field(try Case.data(replies[2]), "sessions"), 0), "firstMessage"));
    try expect(!try truth(replies[3], "success") and !try truth(replies[4], "success"));
    const rejected = try ctx.rpc("{\"type\":\"search_sessions\",\"query\":\"WORDS\"}\n", &.{"--no-session"});
    try expect(rejected.len == 1);
    try eql("PersistenceDisabled", try text(rejected[0], "error"));
}

fn blankPrefixHeaders(ctx: *Case) !void {
    const header_cap = 64 * 1024;
    const pi = try enc(ctx, .{ .type = "session", .version = 3, .id = "blank-prefix", .cwd = ctx.root });
    const row =
        \\{"type":"message","id":"u1","parentId":null,"message":{"role":"user","content":"visible synthetic row"}}
    ;
    const one = "sessions/blank-prefix.jsonl";
    const original = try joined(ctx, one, &.{ "\r\n \t\r", pi, row, "" });
    try ctx.setSeconds(one, 1_700_000_004);

    const exact = try nativeHeader(ctx, "within-boundary", null);
    const exact_padding = try ctx.a.alloc(u8, header_cap - exact.len - 1);
    @memset(exact_padding, '\n');
    const two = "sessions/within-boundary.jsonl";
    const exact_file = try joined(ctx, two, &.{ exact_padding[0 .. exact_padding.len - 1], exact, "\n" });
    try ctx.setSeconds(two, 1_700_000_001);

    const clipped = try nativeHeader(ctx, "clipped-header", null);
    const excess_padding = try ctx.a.alloc(u8, header_cap - clipped.len);
    @memset(excess_padding, '\n');
    _ = try joined(ctx, "sessions/clipped.jsonl", &.{ excess_padding[0 .. excess_padding.len - 1], clipped, "\n" });
    _ = try joined(ctx, "sessions/bad-first.jsonl", &.{ "", "not a record", try nativeHeader(ctx, "bad-first", null), "" });
    const foreign = try enc(ctx, .{ .type = "session", .version = 3, .id = "foreign-prefix", .cwd = try ctx.path("elsewhere") });
    _ = try joined(ctx, "sessions/foreign-prefix.jsonl", &.{ "", foreign, row, "" });

    const files = try ctx.sessionFiles();
    const original_files = try ctx.a.alloc([]const u8, files.len);
    for (files, original_files) |file, *data| data.* = try ctx.read(file);
    const headers = try output(ctx, &.{"--list-sessions"}, null);
    try quotedNames(ctx, headers, "id", &.{ "blank-prefix", "within-boundary" });
    for (headers) |h| {
        try absentField(h, "firstMessage");
        try absentField(h, "messageCount");
    }
    const previews = try output(ctx, &.{ "--session-previews", "--search-sessions", "visible synthetic" }, null);
    try quotedNames(ctx, previews, "id", &.{"blank-prefix"});
    try eql("visible synthetic row", try text(previews[0], "firstMessage"));
    try Case.expectStringList(files, try ctx.sessionFiles());
    for (files, original_files) |file, data| try eql(data, try ctx.read(file));
    const chosen = try ctx.pi(&.{ "--resume", "-i" }, .{ .input = "blank-prefix\n/session\n/session history\n/quit\n" });
    // A foreign Pi archive can be resumed into a derived native ID. Check
    // the actual loaded turn rather than assuming the source ID is reused.
    try has(chosen.stdout, "messages=1 tip=u1");
    try has(chosen.stdout, "visible synthetic row");
    // Looking up the header and preview makes no files. The explicit
    // resume is allowed to write exactly one derived native session.
    const after = try ctx.sessionFiles();
    try std.testing.expectEqual(files.len + 1, after.len);
    var count_derived: usize = 0;
    for (after) |path| {
        for (files) |file| {
            if (Case.eql(path, file)) break;
        } else {
            count_derived += 1;
            const rows = try ctx.jsonLines(try ctx.read(path));
            try expect(rows.len == 2);
            try eql("header", try text(rows[0], "type"));
            try expect(!Case.eql("blank-prefix", try text(rows[0], "id")));
            try eql("u1", try text(rows[0], "tipId"));
            try eql("visible synthetic row", try text(rows[1], "content"));
        }
    }
    try std.testing.expectEqual(@as(usize, 1), count_derived);
    for (files, original_files) |file, data| try eql(data, try ctx.read(file));
    try eql(original, try ctx.read(one));
    try eql(exact_file, try ctx.read(two));
}

fn resumePicker(ctx: *Case) !void {
    _ = try ctx.pi(&.{ "--name", "original", "-p", "start" }, .{});
    const paths = try ctx.sessionFiles();
    try expect(paths.len == 1);
    const p = paths[0];
    const before = try ctx.read(p);
    const rows = try output(ctx, &.{"--list-sessions"}, null);
    try expect(rows.len == 1);
    const entry = rows[0];
    try eql("original", try text(entry, "name"));
    try eql(try ctx.path(p), try text(entry, "path"));
    try expect(try num(entry, "modifiedMs") > 0);
    _ = try ctx.pi(&.{"--resume"}, .{ .input = "unselected input\n", .mock = false });
    _ = try ctx.pi(&.{ "--resume", "-i" }, .{ .input = "\n", .mock = false });
    try eql(before, try ctx.read(p));
    const p1 = try ctx.pi(&.{ "--resume", "-i" }, .{ .input = "no-match\n1\nnext turn\n/quit\n" });
    try has(p1.stdout, "No matching session");
    const saved1 = try ctx.jsonLines(try ctx.read(p));
    try expect(saved1.len >= 2);
    try eql("next turn", try text(saved1[saved1.len - 2], "content"));
    const id = try text(entry, "id");
    const script = try std.mem.concat(ctx.a, u8, &.{ id[0..@min(id.len, 12)], "\nagain\n/quit\n" });
    _ = try ctx.pi(&.{ "--resume", "-i" }, .{ .input = script });
    const saved2 = try ctx.jsonLines(try ctx.read(p));
    try expect(saved2.len >= 2);
    try eql("again", try text(saved2[saved2.len - 2], "content"));
    try expect((try ctx.sessionFiles()).len == 1);
}

fn usageEvidence(ctx: *Case) !void {
    const archive = "stored-usage-evidence.jsonl";
    const original =
        \\{"type":"header","id":"fictional-private-session-id","cwd":".","name":"fictional private session title","tipId":"a2","next_seq":5}
        \\{"type":"message","id":"u1","parentId":null,"role":"user","content":"fictional private user words"}
        \\{"type":"message","id":"a1","parentId":"u1","role":"assistant","api":"fictional private API","provider":"fictional private provider","model":"fictional private model","content":"fictional private answer","usage":{"input":9,"output":4,"cacheRead":0,"cacheWrite":7,"reasoning":0,"cacheWrite1h":2}}
        \\{"type":"message","id":"a2","parentId":"a1","role":"assistant","content":"fictional missing-usage row"}
        \\{"type":"message","id":"a3","parentId":"u1","role":"assistant","content":"fictional inactive branch output","usage":{"input":2,"output":3,"cacheRead":1}}
        \\
    ;
    try ctx.write(archive, original);
    try ctx.write("agent/prompts/session.md", "forbidden duplicate session template");
    try ctx.write("agent/prompts/receipt-neighbor.md", "synthetic unreserved template");
    const listing = try ctx.pi(&.{ "-i", "--no-session" }, .{ .input = "/commands\n/quit\n" });
    try Case.contains(listing.stdout, "/receipt-neighbor [user]");
    try Case.absent(listing.stdout, "/session [user]");
    try Case.absent(listing.stdout, "forbidden duplicate session template");
    try ctx.answersValue(.{.{ .content = "unexpected usage evidence provider request" }});
    const result = try ctx.pi(&.{ "--session", archive, "-i" }, .{
        .input = "/session usage\n/session\tusage\n/session usage=extra\n/quit\n",
    });
    try Case.contains(result.stdout, "Stored usage evidence: 2/3 eligible rows report usage. Not a bill or a context estimate.");
    try Case.contains(result.stdout, "input: 11 observed tokens (2/3 observed; 0 ambiguous zeros; 0 invalid subsets)");
    try Case.contains(result.stdout, "output: 7 observed tokens (2/3 observed; 0 ambiguous zeros; 0 invalid subsets)");
    try Case.contains(result.stdout, "cache read: 1 observed tokens (1/3 observed; 1 ambiguous zeros; 0 invalid subsets)");
    try Case.contains(result.stdout, "reasoning subset: 0 observed tokens (1/3 observed; 0 ambiguous zeros; 0 invalid subsets)");
    try Case.contains(result.stdout, "image output subset: unavailable (0/3 observed; 0 ambiguous zeros; 0 invalid subsets)");
    try Case.contains(result.stdout, "one-hour cache write subset: 2 observed tokens (1/3 observed; 0 ambiguous zeros; 0 invalid subsets)");
    try eql("", result.stderr);
    try expect(std.mem.count(u8, result.stdout, "Usage: /session usage") == 2);
    for ([_][]const u8{
        "fictional-private-session-id",     "fictional private ",                         "fictional missing-usage row",
        "fictional inactive branch output", "unexpected usage evidence provider request",
    }) |forbidden| try Case.absent(result.stdout, forbidden);
    try eql(original, try ctx.read(archive));
}

fn activeUsageEvidence(ctx: *Case) !void {
    const tail =
        \\
        \\{"type":"message","id":"u1","parentId":null,"role":"user","content":"fictional active usage private prompt"}
        \\{"type":"message","id":"a1","parentId":"u1","role":"assistant","content":"fictional active usage private answer","usage":{"input":9,"output":4,"cacheRead":0,"reasoning":0}}
        \\{"type":"message","id":"a2","parentId":"a1","role":"assistant","content":"fictional active usage absent receipt"}
        \\{"type":"message","id":"s1","parentId":"u1","role":"assistant","content":"fictional inactive usage private answer","usage":{"input":2,"output":3,"cacheRead":1}}
        \\
    ;
    const active_header = "{\"type\":\"header\",\"id\":\"usage-active-fictional\",\"cwd\":\".\",\"tipId\":\"a2\",\"next_seq\":5}";
    const empty_header = "{\"type\":\"header\",\"id\":\"usage-empty-fictional\",\"cwd\":\".\",\"tipId\":{\"emptyRoot\":true},\"next_seq\":5}";
    const retained_heading = "Stored usage evidence: 2/3 eligible rows report usage. Not a bill or a context estimate.";
    const active_title = "Active branch usage evidence: ";
    try ctx.write("agent/prompts/session.md", "fictional shadow template must never expand");
    try ctx.answers(&.{});
    for ([_]struct { file: []const u8, original: []const u8, empty: bool }{
        .{ .file = "usage-active.jsonl", .original = active_header ++ tail, .empty = false },
        .{ .file = "usage-empty.jsonl", .original = empty_header ++ tail, .empty = true },
    }) |scenario| {
        try ctx.write(scenario.file, scenario.original);
        const result = try ctx.pi(&.{ "--session", scenario.file, "-i" }, .{
            .input = "/session usage active\n/session usage\n/session usage\tactive\n/session usage active=extra\n/quit\n",
        });
        const active_at = std.mem.indexOf(u8, result.stdout, active_title) orelse return error.MissingActiveUsage;
        const stored_at = std.mem.indexOf(u8, result.stdout, retained_heading) orelse return error.MissingStoredUsage;
        try expect(active_at < stored_at);
        const active = result.stdout[active_at..stored_at];
        const retained = result.stdout[stored_at..];
        if (scenario.empty) {
            try Case.contains(active, "Active branch usage evidence: 0/0 eligible rows report usage.");
            try Case.contains(active, "input: unavailable (0/0 observed; 0 ambiguous zeros; 0 invalid subsets)");
            try Case.contains(active, "output: unavailable (0/0 observed; 0 ambiguous zeros; 0 invalid subsets)");
        } else {
            try Case.contains(active, "Active branch usage evidence: 1/2 eligible rows report usage.");
            try Case.contains(active, "input: 9 observed tokens (1/2 observed; 0 ambiguous zeros; 0 invalid subsets)");
            try Case.contains(active, "output: 4 observed tokens (1/2 observed; 0 ambiguous zeros; 0 invalid subsets)");
            try Case.contains(active, "cache read: unavailable (0/2 observed; 1 ambiguous zeros; 0 invalid subsets)");
            try Case.contains(active, "reasoning subset: 0 observed tokens (1/2 observed; 0 ambiguous zeros; 0 invalid subsets)");
        }
        try Case.contains(retained, "input: 11 observed tokens (2/3 observed; 0 ambiguous zeros; 0 invalid subsets)");
        try Case.contains(retained, "output: 7 observed tokens (2/3 observed; 0 ambiguous zeros; 0 invalid subsets)");
        try expect(std.mem.count(u8, result.stdout, active_title) == 1);
        try expect(std.mem.count(u8, result.stdout, retained_heading) == 1);
        try expect(std.mem.count(u8, result.stdout, "Usage: /session usage") == 2);
        try Case.absent(result.stdout, "fictional ");
        try Case.absent(result.stdout, "usage-active-fictional");
        try Case.absent(result.stdout, "usage-empty-fictional");
        try Case.absent(result.stdout, "MockExhausted");
        try eql("", result.stderr);
        try eql(scenario.original, try ctx.read(scenario.file));
    }
}
