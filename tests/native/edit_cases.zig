//! Exact file resolution and edit behavior over fresh owned fixtures.
const std = @import("std");
const builtin = @import("builtin");
const Case = @import("case.zig");
const tool = @import("tool_cases.zig");
const Call = tool.Call;
const batch = tool.batch;
const rpcResults = @import("search_cases.zig").rpcToolResults;
const expect = std.testing.expect;
const eql = std.testing.expectEqualStrings;
const expectEq = std.testing.expectEqual;
const text = Case.text;
const field = Case.field;
const truth = Case.truth;
const has = Case.contains;
const not = Case.absent;

pub const cases = .{
    .{ "test_existing_name_variants_are_ordered_and_writes_keep_literal_spelling", variants },
    .{ "test_screen_capture_nfd_curly_and_reported_edit_spelling", nfd },
    .{ "test_directory_tools_share_the_resolver_and_never_change_literal_cwd", directory },
    .{ "test_local_file_url_variants_round_trip_and_reject_ambiguous_components", fileUrl },
    .{ "test_native_edit_preview_is_bounded_and_never_replayed_as_provider_output", preview },
    .{ "test_edit_uses_local_line_endings_and_preserves_standalone_breaks", lineEndings },
    .{ "test_pinned_pi_edit_examples_and_failure_classes", pinned },
    .{ "test_compatibility_edits_are_a_host_opt_in_not_a_model_parameter", compatible },
    .{ "test_fuzzy_edit_refuses_partial_expansion_ambiguity_and_oversized_files", fuzzyFail },
    .{ "test_fuzzy_multiline_edit_matches_trailing_spaces_and_retains_other_bytes", fuzzyMultiline },
    .{ "test_edit_batch_is_atomic_and_read_window_is_one_indexed", atomic },
};

pub fn args(ctx: *Case, name: []const u8, body: anytype) !Call {
    return .{ .name = name, .args = try std.json.Stringify.valueAlloc(ctx.a, body, .{}) };
}

fn one(ctx: *Case, name: []const u8, body: anytype, flags: []const []const u8) !Case.Json {
    const got = try batch(ctx, &.{try args(ctx, name, body)}, flags);
    try expectEq(@as(usize, 1), got.len);
    return got[0];
}

fn serialize(ctx: *Case, value: anytype) ![]const u8 {
    return std.json.Stringify.valueAlloc(ctx.a, value, .{});
}

fn noField(row: Case.Json, name: []const u8) !void {
    try expect(row == .object and row.object.get(name) == null);
}

fn variants(ctx: *Case) !void {
    const plain = "10 PM.md";
    const narrow = "10\u{202f}PM.md";
    const literal = "10\u{3000}PM.md";
    try ctx.write(plain, "ordinary");
    try ctx.write(narrow, "narrow");
    const results = try batch(ctx, &.{
        try args(ctx, "read", .{ .path = literal }),
        try args(ctx, "read", .{ .path = narrow }),
        try args(ctx, "write", .{ .path = literal, .content = "literal" }),
        try args(ctx, "edit", .{ .path = literal, .oldText = "literal", .newText = "updated" }),
        try args(ctx, "read", .{ .path = literal }),
    }, &.{});
    try expectEq(@as(usize, 5), results.len);
    for (results) |r| try expect(!try truth(r, "isError"));
    try eql("ordinary", try text(results[0], "text"));
    try eql("narrow", try text(results[1], "text"));
    try eql("updated", try text(results[4], "text"));
    try eql("ordinary", try ctx.read(plain));
    try eql("narrow", try ctx.read(narrow));
    try eql("updated", try ctx.read(literal));
}

fn nfd(ctx: *Case) !void {
    const physical = "Capture d\u{2019}e\u{0301}cran.txt";
    const short = "10\u{202f}pM.note";
    try ctx.write(physical, "macOS name");
    try ctx.write(short, "narrow time");
    const rows = try batch(ctx, &.{
        try args(ctx, "read", .{ .path = "Capture d'\u{00e9}cran.txt" }),
        try args(ctx, "edit", .{ .path = "10\u{00a0}pM.note", .oldText = "time", .newText = "variant" }),
        try args(ctx, "read", .{ .path = "~/10 pM.note" }),
        try args(ctx, "read", .{ .path = "~other/10 pM.note" }),
    }, &.{});
    try expectEq(@as(usize, 4), rows.len);
    try eql("macOS name", try text(rows[0], "text"));
    try has(try text(rows[1], "text"), short);
    try eql("narrow variant", try text(rows[2], "text"));
    try expect(try truth(rows[3], "isError"));
    try eql("narrow variant", try ctx.read(short));
    try expect(!(try ctx.exists("10 pM.note")));
}

fn directory(ctx: *Case) !void {
    const real = "@a b/found.txt";
    const typed = "@a\u{2009}b";
    try ctx.write(real, "one match");
    const rows = try batch(ctx, &.{
        try args(ctx, "ls", .{ .path = typed }),
        try args(ctx, "find", .{ .path = typed, .pattern = "*.txt" }),
        try args(ctx, "grep", .{ .path = typed, .pattern = "match" }),
        try args(ctx, "grep", .{ .path = typed ++ "/found.txt", .pattern = "one" }),
    }, &.{ "--tools", "ls,find,grep" });
    try expectEq(@as(usize, 4), rows.len);
    for (rows) |row| {
        try expect(!try truth(row, "isError"));
        try has(try text(row, "text"), "found.txt");
    }
    const raw = try ctx.a.dupe(u8, try text(rows[3], "text"));
    for (raw) |*c| if (c.* == '\\') {
        c.* = '/';
    };
    try has(raw, real);
    try ctx.makeDir(typed);
    try ctx.answersValue(.{.{ .expect = .{ .last_contains = "one match" }, .content = "verified" }});
    _ = try ctx.pi(&.{ "-p", "--no-session", "@found.txt", "check" }, .{ .cwd = typed, .success = false });
    try ctx.write(typed ++ "/one file.txt", "one match");
    const verified = try ctx.pi(&.{ "-p", "--no-session", "@one\u{00a0}file.txt", "check" }, .{ .cwd = typed });
    try eql("verified", std.mem.trim(u8, verified.stdout, " \t\r\n"));
}

fn fixtureUri(ctx: *Case, rel: []const u8) ![]const u8 {
    const path = try ctx.path(rel);
    var bytes: std.ArrayList(u8) = .empty;
    try bytes.appendSlice(ctx.a, if (builtin.os.tag == .windows) "file:///" else "file://");
    const hex = "0123456789ABCDEF";
    for (path, 0..) |c, i| {
        if (c == '/' or (builtin.os.tag == .windows and c == '\\')) {
            try bytes.append(ctx.a, '/');
        } else if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-._~", c) != null or
            (builtin.os.tag == .windows and i == 1 and c == ':'))
        {
            try bytes.append(ctx.a, c);
        } else try bytes.appendSlice(ctx.a, &.{ '%', hex[c >> 4], hex[c & 15] });
    }
    return bytes.items;
}

fn fileUrl(ctx: *Case) !void {
    const typed = "a%#10 am.txt";
    const existing = "a%#10\u{202f}am.txt";
    const typed_url = try fixtureUri(ctx, typed);
    const old_url = try fixtureUri(ctx, existing);
    try ctx.write(existing, "before");
    const rows = try batch(ctx, &.{
        try args(ctx, "read", .{ .path = typed_url }),
        try args(ctx, "edit", .{ .path = typed_url, .oldText = "before", .newText = "after" }),
        try args(ctx, "write", .{ .path = typed_url, .content = "separate" }),
    }, &.{});
    try expectEq(@as(usize, 3), rows.len);
    try eql("before", try text(rows[0], "text"));
    try has(try text(rows[1], "text"), old_url);
    try expect(!try truth(rows[2], "isError"));
    try eql("after", try ctx.read(existing));
    try eql("separate", try ctx.read(typed));
    for ([_][]const u8{ "%", "%00", "%2Fescape", "%FF" }) |suffix| {
        const bad = try one(ctx, "write", .{ .path = try std.mem.concat(ctx.a, u8, &.{ typed_url, suffix }), .content = "denied" }, &.{});
        try expect(try truth(bad, "isError"));
    }
    const bad = try one(ctx, "write", .{ .path = "file://example.invalid/unreachable", .content = "denied" }, &.{});
    try expect(try truth(bad, "isError"));
    try eql("separate", try ctx.read(typed));
    try ctx.answersValue(.{.{ .expect = .{ .last_contains = "separate" }, .content = "file url" }});
    const attachment = try std.mem.concat(ctx.a, u8, &.{ "@", typed_url });
    const result = try ctx.pi(&.{ "-p", "--no-session", attachment, "read" }, .{});
    try eql("file url", std.mem.trim(u8, result.stdout, " \t\r\n"));
}

fn preview(ctx: *Case) !void {
    const original = "\xef\xbb\xbfuntouched\r\nkeep\nold\nprivate\r\nlast\n";
    const edited = "\xef\xbb\xbfuntouched\r\nkeep\nnew\nline\nprivate\r\ndone\n";
    const payload = .{ .path = "partial.txt", .edits = .{
        .{ .oldText = "last", .newText = "done" },
        .{ .oldText = "old", .newText = "new\nline" },
    } };
    const diff = "-3 old\n+3 new\n+4 line\n-5 last\n+6 done\n";
    try ctx.write("partial.txt", original);
    const rows = try rpcResults(ctx, &.{try args(ctx, "edit", payload)}, &.{ "--tools", "edit", "--session", "preview.jsonl" }, "change", "get_messages");
    const tools = try ctx.pick(rows, "type", "tool_execution_end");
    try expectEq(@as(usize, 1), tools.len);
    const details = try field(try field(tools[0], "result"), "details");
    try ctx.expectJson(try serialize(ctx, .{ .diff = diff, .firstChangedLine = 3, .truncated = false }), details);
    try eql(edited, try ctx.read("partial.txt"));
    try not(try serialize(ctx, rows), "private");
    const messages = try field(try Case.data(rows[rows.len - 1]), "messages");
    try expect(messages == .array);
    const results = try ctx.pick(messages.array.items, "role", "toolResult");
    try expectEq(@as(usize, 1), results.len);
    try noField(results[0], "details");
    try not(try serialize(ctx, results[0]), "+3 new");
    try not(try ctx.read("preview.jsonl"), "firstChangedLine");
    try ctx.write("partial.txt", original);
    try eql(diff, try text(try one(ctx, "edit", payload, &.{}), "diff"));
    try ctx.write("partial.txt", original);
    const bad = try one(ctx, "edit", .{ .path = "partial.txt", .oldText = "old", .newText = "no\x00bytes" }, &.{});
    try expect(try truth(bad, "isError"));
    try noField(bad, "diff");
    try eql(original, try ctx.read("partial.txt"));
}

fn lineEndings(ctx: *Case) !void {
    for ([_][4][]const u8{
        .{ "a\rb\nc", "b", "", "a\r\n\nc" },
        .{ "a\rb\nc", "b", "\nB", "a\r\n\nB\nc" },
        .{ "a\rb\rc", "a\nb", "x\ny", "x\ry\rc" },
        .{ "a\nb\r\nc", "b\n", "B\nC\n", "a\nB\r\nC\r\nc" },
        .{ "a\r\nb\nc", "b\n", "B\nC\n", "a\r\nB\nC\nc" },
    }) |row| {
        try ctx.write("mixed.md", row[0]);
        const reply = try one(ctx, "edit", .{ .path = "mixed.md", .oldText = row[1], .newText = row[2] }, &.{});
        try expect(!try truth(reply, "isError"));
        try eql(row[3], try ctx.read("mixed.md"));
    }
}

fn pinned(ctx: *Case) !void {
    const manifest = try field(try ctx.parse(@embedFile("edit-cases-pin")), "cases");
    try expect(manifest == .array and manifest.array.items.len == 26);
    for ([_]bool{ false, true }) |fuzzy| {
        var calls: std.ArrayList(Call) = .empty;
        var sources: std.ArrayList([]const u8) = .empty;
        var names: std.ArrayList([]const u8) = .empty;
        var chosen: std.ArrayList(Case.Json) = .empty;
        for (manifest.array.items) |row| {
            if (try truth(row, "fuzzy") != fuzzy) continue;
            const name = try std.fmt.allocPrint(ctx.a, "example-{d}.txt", .{calls.items.len});
            const content = try text(row, "source");
            try ctx.write(name, content);
            try names.append(ctx.a, name);
            try sources.append(ctx.a, content);
            try chosen.append(ctx.a, row);
            try calls.append(ctx.a, try args(ctx, "edit", .{ .path = name, .edits = try field(row, "edits") }));
        }
        const responses = try batch(ctx, calls.items, if (fuzzy) &.{ "--tools", "edit", "--fuzzy-edits" } else &.{ "--tools", "edit" });
        try expectEq(calls.items.len, responses.len);
        for (chosen.items, names.items, sources.items, responses) |row, name, prior, rsp| {
            const result = try ctx.read(name);
            try expect(row == .object);
            if (row.object.get("error")) |bad| {
                try expect(try truth(rsp, "isError"));
                try has(try text(rsp, "text"), try Case.jsonText(bad));
                try eql(prior, result);
            } else {
                try expect(!try truth(rsp, "isError"));
                if (row.object.get("equal")) |equal| {
                    try eql(try Case.jsonText(equal), result);
                } else if (row.object.get("contains")) |fragment| {
                    try has(result, try Case.jsonText(fragment));
                } else {
                    try expect(try truth(row, "successOnly"));
                    try has(try text(rsp, "text"), "Edited");
                }
            }
        }
    }
}

fn compatible(ctx: *Case) !void {
    const prior = "\u{201c}\u{fb01}eld\u{201d} \u{2026} Cafe\u{0301}\u{2009}\u{2013}\u{00a0}code   \r\nkeep\n";
    const path = "unicode.txt";
    const edits = .{
        .{ .oldText = "field", .newText = "entry" },
        .{ .oldText = "Caf\u{00e9} - code", .newText = "SDK" },
    };
    const ordinary = .{ .path = path, .edits = edits };
    try ctx.write(path, prior);
    for ([_][]const []const u8{ &.{}, &.{ "--fuzzy-edits", "--read-only" }, &.{ "--fuzzy-edits", "--no-tools" } }) |flags| {
        try expect(try truth(try one(ctx, "edit", ordinary, flags), "isError"));
        try eql(prior, try ctx.read(path));
    }
    try expect(try truth(try one(ctx, "edit", .{ .path = path, .edits = edits, .fuzzy = true }, &.{}), "isError"));
    try eql(prior, try ctx.read(path));
    const allowed = try one(ctx, "edit", ordinary, &.{"--fuzzy-edits"});
    try expect(!try truth(allowed, "isError"));
    try has(try text(allowed, "text"), "compatible matching enabled");
    try eql("\u{201c}entry\u{201d} \u{2026} SDK   \r\nkeep\n", try ctx.read(path));
    try not(try text(allowed, "diff"), "keep");
}

fn fuzzyFail(ctx: *Case) !void {
    const path = "unicode.txt";
    const huge = try ctx.a.alloc(u8, 1024 * 1024 + "missing".len);
    @memset(huge[0 .. 1024 * 1024], 'a');
    @memcpy(huge[1024 * 1024 ..], "missing");
    for ([_][3][]const u8{
        .{ "\u{fb01}", "f", "PartialNormalizationMatch" },
        .{ "\u{fb01}", "i", "PartialNormalizationMatch" },
        .{ "q\u{0301}\u{0323}", "q\u{0323}", "PartialNormalizationMatch" },
        .{ "two\u{00a0}words / two words", "two words", "OldTextNotUnique" },
        .{ "lower", "LOWER", "OldTextNotFound" },
        .{ huge, "missing", "FuzzyEditTooLarge" },
    }) |input| {
        try ctx.write(path, input[0]);
        const rejected = try one(ctx, "edit", .{ .path = path, .oldText = input[1], .newText = "x" }, &.{"--fuzzy-edits"});
        try expect(try truth(rejected, "isError"));
        try has(try text(rejected, "text"), input[2]);
        try eql(input[0], try ctx.read(path));
        try noField(rejected, "diff");
    }
}

fn fuzzyMultiline(ctx: *Case) !void {
    const path = "style.txt";
    try ctx.write(path, "\xef\xbb\xbfa\r\nfoo   \r\nb\n");
    const changed = try one(ctx, "edit", .{ .path = path, .oldText = "foo\n", .newText = "FOO\n" }, &.{"--fuzzy-edits"});
    try expect(!try truth(changed, "isError"));
    try eql("\xef\xbb\xbfa\r\nFOO\r\nb\n", try ctx.read(path));
}

fn atomic(ctx: *Case) !void {
    const original = "\xef\xbb\xbfalpha\r\nbeta\r\ngamma\r\n";
    try ctx.write("f.txt", original);
    const rejected = try one(ctx, "edit", .{ .path = "f.txt", .edits = .{
        .{ .oldText = "alpha", .newText = "wrong" },
        .{ .oldText = "bet", .newText = "bad" },
        .{ .oldText = "eta", .newText = "bad" },
    } }, &.{});
    try expect(try truth(rejected, "isError"));
    try has(try text(rejected, "text"), "OverlappingEdits");
    try eql(original, try ctx.read("f.txt"));
    const result = try batch(ctx, &.{
        try args(ctx, "edit", .{ .path = "f.txt", .edits = .{
            .{ .oldText = "gamma", .newText = "beta" },
            .{ .oldText = "beta", .newText = "one\ntwo" },
        } }),
        try args(ctx, "read", .{ .path = "f.txt", .offset = 2, .limit = 2 }),
        try args(ctx, "read", .{ .path = "f.txt", .offset = 0 }),
    }, &.{});
    try expectEq(@as(usize, 3), result.len);
    try expect(!try truth(result[0], "isError"));
    try eql("\xef\xbb\xbfalpha\r\none\r\ntwo\r\nbeta\r\n", try ctx.read("f.txt"));
    try expect(std.mem.startsWith(u8, try text(result[1], "text"), "one\ntwo"));
    try has(try text(result[1], "text"), "offset=4");
    try expect(try truth(result[2], "isError"));
}
