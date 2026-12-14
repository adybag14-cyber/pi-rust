//! Independent search and matching expectations over owned local fixtures.
const std = @import("std");
const builtin = @import("builtin");
const Case = @import("case.zig");
const tools = @import("tool_cases.zig");
const Json = Case.Json;
const Call = tools.Call;
const batch = tools.batch;
const eql = std.testing.expectEqualStrings;
const expect = std.testing.expect;
const expectEq = std.testing.expectEqual;
const text = Case.text;
const field = Case.field;
const num = Case.number;
const at = Case.at;
const has = Case.contains;
const not = Case.absent;
const truth = Case.truth;

pub const cases = .{
    .{ "test_search_exact_and_over_limit_report_distinct_details_without_replay", exact },
    .{ "test_grep_reports_long_lines_and_looks_past_a_full_page", grepLong },
    .{ "test_ls_stable_order_and_limit", listOrder },
    .{ "test_counted_regex_against_independent_line_matches", regexCounted },
    .{ "test_path_filters_expand_once_and_anchor_at_search_directory", globs },
    .{ "test_regex_context_and_nested_ignore_rules", ignoreRules },
    .{ "test_read_only_and_wildcard_deny_win_over_allowlist", deny },
};

fn serialize(ctx: *Case, value: anytype) ![]const u8 {
    return std.json.Stringify.valueAlloc(ctx.a, value, .{});
}

pub fn rpcToolResults(ctx: *Case, calls: []const Call, flags: []const []const u8, prompt: []const u8, verb: []const u8) ![]const Json {
    const Item = struct { id: []const u8, name: []const u8, arguments: Json };
    const items = try ctx.a.alloc(Item, calls.len);
    for (items, calls, 0..) |*to, call, i| to.* = .{
        .id = try std.fmt.allocPrint(ctx.a, "{d}", .{i}),
        .name = call.name,
        .arguments = try ctx.parse(call.args),
    };
    try ctx.answersValue(.{ .{ .tool_calls = items }, .{ .content = "done" } });
    const start = try serialize(ctx, .{ .type = "prompt", .message = prompt });
    const follow = try serialize(ctx, .{ .type = verb });
    return ctx.rpc(try std.mem.concat(ctx.a, u8, &.{ start, "\n", follow, "\n" }), flags);
}

fn exact(ctx: *Case) !void {
    try ctx.write("work/one.txt", "hit\nhit\nlast\n");
    try ctx.write("work/two.txt", "excluded\n");
    const calls = [_]Call{
        .{ .name = "grep", .args = "{\"pattern\":\"hit\",\"path\":\"work/one.txt\",\"context\":1,\"limit\":2}" },
        .{ .name = "grep", .args = "{\"pattern\":\"hit\",\"path\":\"work/one.txt\",\"context\":1,\"limit\":1}" },
        .{ .name = "find", .args = "{\"pattern\":\"*.txt\",\"path\":\"work\",\"limit\":2}" },
        .{ .name = "find", .args = "{\"pattern\":\"*.txt\",\"path\":\"work\",\"limit\":1}" },
        .{ .name = "ls", .args = "{\"path\":\"work\",\"limit\":2}" },
        .{ .name = "ls", .args = "{\"path\":\"work\",\"limit\":1}" },
    };
    const rows = try rpcToolResults(ctx, &calls, &.{ "--read-only", "--no-session", "--tools", "grep,find,ls" }, "check limits", "get_messages");
    const ended = try ctx.pick(rows, "type", "tool_execution_end");
    try expectEq(calls.len, ended.len);
    for (ended, calls) |event, call| {
        try eql(call.name, try text(event, "toolName"));
        try expect(!try truth(event, "isError"));
    }
    const markers = [_][]const u8{ "matchLimitReached", "resultLimitReached", "entryLimitReached" };
    for (markers, 0..) |key, i| {
        const no_cap = try field(ended[2 * i], "result");
        const clip = try field(ended[2 * i + 1], "result");
        try expect(no_cap == .object and no_cap.object.get("details") == null);
        try not(try text(try at(try field(no_cap, "content"), 0), "text"), "limit reached");
        const details = try field(clip, "details");
        try expect(details == .object and details.object.count() == 1 and try num(details, key) == 1);
        try has(try text(try at(try field(clip, "content"), 0), "text"), "limit reached");
    }
    const over = try text(try at(try field(try field(ended[1], "result"), "content"), 0), "text");
    try has(over, "-2-hit");
    try not(over, ":2:hit");
    const responses = try ctx.pick(rows, "command", "get_messages");
    try expectEq(@as(usize, 1), responses.len);
    const saved = try serialize(ctx, try field(try Case.data(responses[0]), "messages"));
    for (markers) |key| try not(saved, key);
}

fn countSubstring(haystack: []const u8, needle: []const u8) usize {
    var iter = std.mem.splitSequence(u8, haystack, needle);
    _ = iter.next();
    var n: usize = 0;
    while (iter.next() != null) n += 1;
    return n;
}

fn grepLong(ctx: *Case) !void {
    try ctx.write("a/large.txt", "hit" ++ ("\u{03bb}" ** 280) ++ "\n" ++ ("other\n" ** 25) ++ "hit\n");
    try ctx.write("a/small.txt", "hit\n");
    const rows = try batch(ctx, &.{
        .{ .name = "grep", .args = "{\"path\":\"a/large.txt\",\"pattern\":\"hit\",\"limit\":1}" },
        .{ .name = "grep", .args = "{\"path\":\"a\",\"pattern\":\"hit\",\"limit\":2}" },
        .{ .name = "grep", .args = "{\"path\":\"a\",\"pattern\":\"hit\",\"limit\":3}" },
    }, &.{ "--tools", "grep" });
    try expectEq(@as(usize, 3), rows.len);
    try ctx.expectJson("{\"matchLimitReached\":1,\"linesTruncated\":true}", try field(rows[0], "searchDetails"));
    try expect(try num(try field(rows[1], "searchDetails"), "matchLimitReached") == 2);
    try ctx.expectJson("{\"linesTruncated\":true}", try field(rows[2], "searchDetails"));
    const output = try text(rows[2], "text");
    try not(output, "[Result limit reached]");
    try expectEq(@as(usize, 3), countSubstring(output, ":hit"));
    try not(output, "\u{fffd}");
}

fn listOrder(ctx: *Case) !void {
    for ([_][]const u8{ "zeta", "Alpha", ".dot", "beta" }) |name| try ctx.write(try std.fmt.allocPrint(ctx.a, "content/{s}", .{name}), "example");
    const rows = try batch(ctx, &.{.{ .name = "ls", .args = "{\"path\":\"content\",\"limit\":3}" }}, &.{ "--tools", "ls" });
    try expectEq(@as(usize, 1), rows.len);
    var iter = std.mem.tokenizeAny(u8, try text(rows[0], "text"), "\r\n");
    for ([_][]const u8{ "f .dot", "f Alpha", "f beta", "... (limit reached)" }) |row| try eql(row, iter.next() orelse return error.MissingLine);
    try expect(iter.next() == null);
}

fn asciiWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

// Each small oracle is a separate literal-language predicate, not the
// production regex parser or a comparison against captured output.
fn expectedMatch(index: usize, line: []const u8) bool {
    if (line.len == 0) return false;
    return switch (index) {
        0 => blk: {
            var tokens: usize = 0;
            var i: usize = 0;
            while (i < line.len) {
                const n: usize = if (line[i] == 'a') 1 else if (std.mem.startsWith(u8, line[i..], "bb")) 2 else break :blk false;
                i += n;
                tokens += 1;
            }
            break :blk tokens >= 2 and tokens <= 4;
        },
        1 => blk: {
            var i: usize = 0;
            while (i < line.len) {
                const n: usize = if (line[i] == 'b') 1 else if (std.mem.startsWith(u8, line[i..], "ab")) 2 else break :blk false;
                i += n;
            }
            break :blk true;
        },
        2 => blk: {
            var i: usize = 1;
            while (i + 1 < line.len) : (i += 1) {
                if (asciiWord(line[i - 1]) and std.mem.startsWith(u8, line[i..], "ba")) break :blk true;
            }
            break :blk false;
        },
        3 => blk: {
            var remaining = line;
            var n: usize = 0;
            while (std.mem.startsWith(u8, remaining, "λ")) : (n += 1) remaining = remaining["λ".len..];
            break :blk remaining.len == 0 and n >= 2;
        },
        4 => blk: {
            var tokens: usize = 0;
            var i: usize = 0;
            while (i < line.len) : (tokens += 1) {
                if (line[i] != 'a') break :blk false;
                i += 1;
                for (0..2) |_| {
                    if (i < line.len and line[i] == 'b') i += 1 else break;
                }
            }
            break :blk tokens >= 1 and tokens <= 2;
        },
        5 => line.len >= 2 and std.ascii.isDigit(line[line.len - 2]) and std.ascii.isDigit(line[line.len - 1]),
        6 => std.mem.indexOf(u8, line, "aa") != null,
        7 => Case.eql(line, "a"),
        else => unreachable,
    };
}

fn regexCounted(ctx: *Case) !void {
    var lines: std.ArrayList([]const u8) = .empty;
    for (1..6) |n| {
        for (0..(@as(usize, 1) << @as(u6, @intCast(n)))) |value| {
            const row = try ctx.a.alloc(u8, n);
            for (row, 0..) |*out, shift| out.* = if (value & (@as(usize, 1) << @as(u6, @intCast(n - shift - 1))) == 0) 'a' else 'b';
            try lines.append(ctx.a, row);
        }
    }
    try lines.appendSlice(ctx.a, &.{ "a123", "λ", "λλ", "λλλ", "id:0", "id:03", "id:044" });
    try ctx.write("sample.txt", try std.mem.join(ctx.a, "\n", lines.items));
    const patterns = [_][]const u8{ "^(?:a|bb){2,4}?$", "^(a?b){1,}$", "\\Bba{1,2}", "^λ{2,}$", "^(?:ab{0,2}){1,2}$", "\\d{2,3}$", "a{2}b?", "^(?:x{0}){2,}a$", "x{3,1}", "(?:ab){900}" };
    var calls: [patterns.len]Call = undefined;
    for (&calls, patterns) |*row, pattern| row.* = .{
        .name = "grep",
        .args = try serialize(ctx, .{ .pattern = pattern, .path = "sample.txt", .limit = 500 }),
    };
    const results = try batch(ctx, &calls, &.{ "--read-only", "--tools", "grep" });
    try expectEq(calls.len, results.len);
    for (results[0..8], 0..) |result, i| {
        try expect(!try truth(result, "isError"));
        var actual: std.ArrayList(usize) = .empty;
        var rows = std.mem.tokenizeAny(u8, try text(result, "text"), "\r\n");
        while (rows.next()) |row| {
            if (!std.mem.startsWith(u8, row, "sample.txt:")) continue;
            var fields = std.mem.splitScalar(u8, row, ':');
            _ = fields.next();
            try actual.append(ctx.a, try std.fmt.parseInt(usize, fields.next() orelse return error.MissingLineNumber, 10));
        }
        var expected: std.ArrayList(usize) = .empty;
        for (lines.items, 1..) |line, j| if (expectedMatch(i, line)) try expected.append(ctx.a, j);
        try std.testing.expectEqualSlices(usize, expected.items, actual.items);
    }
    for (results[8..]) |result| try expect(try truth(result, "isError"));
}

fn slash(ctx: *Case, path: []const u8) ![]const u8 {
    const copy = try ctx.a.dupe(u8, path);
    for (copy) |*c| if (c.* == '\\') {
        c.* = '/';
    };
    return std.mem.trimEnd(u8, copy, "/");
}

fn resultSet(ctx: *Case, s: []const u8, prefix: ?[]const u8) !std.StringHashMapUnmanaged(void) {
    var set: std.StringHashMapUnmanaged(void) = .empty;
    var lines = std.mem.tokenizeAny(u8, s, "\r\n");
    while (lines.next()) |line| {
        const token = if (prefix) |delim|
            line[0 .. std.mem.indexOf(u8, line, delim) orelse continue]
        else
            line;
        try set.put(ctx.a, try slash(ctx, token), {});
    }
    return set;
}

fn setEquals(actual: std.StringHashMapUnmanaged(void), expected: []const []const u8) !void {
    try expectEq(expected.len, actual.count());
    for (expected) |name| {
        if (!actual.contains(name)) std.debug.print("missing fixture path {s}\n", .{name});
        try expect(actual.contains(name));
    }
}

fn globs(ctx: *Case) !void {
    const paths = [_][]const u8{ "src/a.ts", "src/B.TS", "src/deep/c.jsx", "pkg/src/d.ts", "test/e.tsx", "src/0.ts", "extra/.hidden.ts", "src/É.ts" };
    for (paths) |name| try ctx.write(name, "marker");
    const rooted = try std.fmt.allocPrint(ctx.a, "{s}{c}*.TS", .{ try ctx.path("src"), std.fs.path.sep });
    const special = if (builtin.os.tag == .windows) ".\\src\\**\\*.jsx" else "test/bracket\\[0\\]";
    if (builtin.os.tag != .windows) try ctx.write("test/bracket[0]", "marker");
    const wanted = [_]struct { filter: []const u8, names: []const []const u8 }{
        .{ .filter = "././src/[a-z].ts", .names = &.{ "src/a.ts", "src/B.TS" } },
        .{ .filter = "**/src/[!0-9].ts", .names = &.{ "src/a.ts", "src/B.TS", "pkg/src/d.ts", "src/É.ts" } },
        .{ .filter = "src/**", .names = &.{ "src/a.ts", "src/B.TS", "src/deep/c.jsx", "src/deep", "src/0.ts", "src/É.ts" } },
        .{ .filter = "{test,src}/**/*.{jsx,tsx}", .names = &.{ "test/e.tsx", "src/deep/c.jsx" } },
        .{ .filter = "*.TS", .names = &.{"src/B.TS"} },
        .{ .filter = "?.ts", .names = &.{ "src/a.ts", "src/B.TS", "pkg/src/d.ts", "src/0.ts", "src/É.ts" } },
        .{ .filter = "*.ts", .names = &.{ "src/a.ts", "src/B.TS", "pkg/src/d.ts", "src/0.ts", "extra/.hidden.ts", "src/É.ts" } },
        .{ .filter = rooted, .names = &.{"src/B.TS"} },
        .{ .filter = special, .names = if (builtin.os.tag == .windows) &.{"src/deep/c.jsx"} else &.{"test/bracket[0]"} },
    };
    var calls: [wanted.len + 4]Call = undefined;
    for (wanted, 0..) |row, i| calls[i] = .{ .name = "find", .args = try serialize(ctx, .{ .pattern = row.filter }) };
    calls[wanted.len..].* = .{
        .{ .name = "grep", .args = "{\"glob\":\"./{src,test}/**/*.{ts,tsx}\",\"pattern\":\"marker\"}" },
        .{ .name = "grep", .args = "{\"glob\":\"!./src/**\",\"pattern\":\"marker\"}" },
        .{ .name = "find", .args = "{\"pattern\":\"[z-a]\"}" },
        .{ .name = "grep", .args = try serialize(ctx, .{ .glob = "{a,b}" ** 7, .pattern = "marker" }) },
    };
    const rows = try batch(ctx, &calls, &.{ "--tools", "grep,find" });
    try expectEq(calls.len, rows.len);
    for (wanted, rows[0..wanted.len]) |rule, row| {
        try expect(!try truth(row, "isError"));
        try setEquals(try resultSet(ctx, try text(row, "text"), null), rule.names);
    }
    const included = try resultSet(ctx, try text(rows[wanted.len], "text"), ":1:");
    try setEquals(included, &.{ "src/a.ts", "src/0.ts", "src/É.ts", "test/e.tsx" });
    const excluded = try resultSet(ctx, try text(rows[wanted.len + 1], "text"), ":1:");
    try expect(!excluded.contains("src/a.ts") and excluded.contains("pkg/src/d.ts") and excluded.contains("extra/.hidden.ts"));
    try has(try text(rows[wanted.len + 2], "text"), "InvalidGlob");
    try has(try text(rows[wanted.len + 3], "text"), "GlobTooComplex");
}

fn ignoreRules(ctx: *Case) !void {
    try ctx.write(".gitignore", "*.tmp\nbuild/\n");
    try ctx.write("src/.gitignore", "*.zig\n!main.zig\n");
    for ([_][]const u8{ "src/other.zig", "src/discard.tmp", "build/ignore.zig" }) |path| try ctx.write(path, "pub fn ignored() {}");
    try ctx.write("src/main.zig", "first\npub fn foo() {}\nmiddle\npub fn bar() {}\nlast\n");
    const rows = try batch(ctx, &.{
        .{ .name = "grep", .args = "{\"pattern\":\"^pub\\\\s+fn\\\\s+\\\\w+\\\\(\",\"glob\":\"**/*.zig\",\"context\":1}" },
        .{ .name = "find", .args = "{\"pattern\":\"**/*.zig\"}" },
        .{ .name = "grep", .args = "{\"pattern\":\"FOO()\",\"ignoreCase\":true,\"literal\":true,\"path\":\"src/main.zig\"}" },
        .{ .name = "grep", .args = "{\"pattern\":\"foo\",\"context\":-1}" },
    }, &.{ "--tools", "+grep,+find" });
    try expectEq(@as(usize, 4), rows.len);
    const grep = try text(rows[0], "text");
    try expectEq(@as(usize, 1), countSubstring(grep, "middle"));
    try has(grep, ":2:pub fn foo");
    try has(grep, "-5-last");
    try not(grep, "ignored");
    try eql("src/main.zig", try slash(ctx, std.mem.trim(u8, try text(rows[1], "text"), " \t\r\n")));
    try has(try text(rows[2], "text"), "foo()");
    try expect(try truth(rows[3], "isError"));
}

fn deny(ctx: *Case) !void {
    const rows = try batch(ctx, &.{
        .{ .name = "write", .args = "{\"path\":\"new.txt\",\"content\":\"no\"}" },
        .{ .name = "edit", .args = "{\"path\":\"new.txt\",\"oldText\":\"a\",\"newText\":\"b\"}" },
        .{ .name = "bash", .args = "{\"command\":\"echo hello\"}" },
        .{ .name = "grep", .args = "{\"pattern\":\"query\"}" },
        .{ .name = "read", .args = "{\"path\":\"missing.txt\"}" },
    }, &.{ "--read-only", "--tools", "*", "--exclude-tools", "gr*" });
    try expectEq(@as(usize, 5), rows.len);
    try expect(!(try ctx.exists("new.txt")));
    for (rows[0..4]) |disabled| {
        try expect(try truth(disabled, "isError"));
        try has(try text(disabled, "text"), "tool disabled");
    }
    try not(try text(rows[4], "text"), "disabled");
}
