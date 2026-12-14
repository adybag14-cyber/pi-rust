//! Session usage and ancestry accounting checked without a provider.
const std = @import("std");
const Case = @import("case.zig");
const Json = Case.Json;
const expect = std.testing.expect;
const eql = std.testing.expectEqualStrings;
const text = Case.text;
const field = Case.field;
const num = Case.number;
const at = Case.at;
const has = Case.contains;
const not = Case.absent;

pub const cases = .{
    .{ "test_whole_file_stats_count_all_pi_usage_sources_without_reading_payloads_as_instructions", allSources },
    .{ "test_whole_file_model_groups_are_opt_in_bounded_and_explicit", grouped },
    .{ "test_stats_ancestry_uses_parent_links_not_prefixes_or_projected_context", ancestry },
    .{ "test_graph_locations_and_usage_match_an_independent_seeded_ancestry_walk", seeded },
};

fn serialize(ctx: *Case, value: anytype) ![]const u8 {
    return std.json.Stringify.valueAlloc(ctx.a, value, .{});
}

fn jsonStats(ctx: *Case, path: []const u8) !Json {
    return ctx.parse((try ctx.pi(&.{ "--mode", "json", "--session-stats", path }, .{ .mock = false })).stdout);
}

fn nearly(row: Json, key: []const u8, expected: f64) !void {
    const value = try field(row, key);
    const val: f64 = switch (value) {
        .float => value.float,
        .integer => @floatFromInt(value.integer),
        else => return error.ExpectedNumber,
    };
    try std.testing.expectApproxEqAbs(expected, val, 0.0000001);
}

fn tokens(report: Json) !i64 {
    return num(try field(try field(report, "totals"), "tokens"), "total");
}

fn allSources(ctx: *Case) !void {
    const cost = "\"cost\":{\"input\":0.1,\"output\":0.1,\"cacheRead\":0,\"cacheWrite\":0,\"total\":0.2}";
    const same_keys = "\"input\":5,\"output\":3,\"cacheRead\":2,\"cacheWrite\":1,\"reasoning\":2,\"cacheWrite1h\":1,";
    const usage = "\"usage\":{" ++ same_keys ++ cost ++ "}";
    const reported = "\"usage\":{" ++ same_keys ++ "\"cost\":{\"input\":0.1,\"output\":0.1,\"cacheRead\":0,\"cacheWrite\":0,\"total\":0.2,\"totalFromProvider\":true}}";
    const header = "{\"type\":\"session\",\"version\":3,\"id\":\"private_id\",\"cwd\":\"sensitive\"}\n" ++
        "{\"type\":\"message\",\"id\":\"a\",\"parentId\":null,\"message\":{\"role\":\"assistant\",\"content\":\"private_text\",";
    const mid = "{\"type\":\"message\",\"id\":\"b\",\"parentId\":\"a\",\"message\":{\"role\":\"toolResult\",\"content\":\"private_tool\"," ++ usage ++ "}}\n" ++
        "{\"type\":\"usage\",\"id\":\"c\",\"parentId\":\"a\",\"note\":\"private_note\"," ++ reported ++ "}\n" ++
        "{\"type\":\"compaction\",\"id\":\"d\",\"parentId\":\"c\",\"firstKeptEntryId\":\"c\",\"summary\":\"private_summary\"," ++ usage ++ "}\n" ++
        "{\"type\":\"branch_summary\",\"id\":\"e\",\"parentId\":\"d\",\"summary\":\"private_branch\"," ++ usage ++ "}\n" ++
        "{\"type\":\"custom\",\"id\":\"f\",\"parentId\":\"";
    const end = "\"," ++ usage ++ ",\"data\":\"private_extension\"}\n";
    const source = header ++ usage ++ "}}\n" ++ mid ++ "e" ++ end;
    const p = "counts.jsonl";
    try ctx.write(p, source);
    const summary = try ctx.pi(&.{ "--offline", "--session-stats", p }, .{ .mock = false });
    try has(summary.stdout, "Known tokens=55");
    try not(summary.stdout, "private");
    try not(summary.stderr, "private");
    const data = try ctx.pi(&.{ "--session-stats", p, "--mode", "json" }, .{ .mock = false });
    try not(data.stdout, "private");
    try not(data.stderr, "private");
    const report = try ctx.parse(data.stdout);
    try ctx.expectJson("{\"assistant\":1,\"toolResult\":1,\"usage\":1,\"compaction\":1,\"branch_summary\":1}", try field(report, "byKind"));
    try eql("whole_file", try text(report, "scope"));
    try expect(try tokens(report) == 55);
    try eql("mixed", try text(try field(report, "totals"), "costBasis"));
    try nearly(try field(report, "totals"), "cost", 1);
    try eql(source, try ctx.read(p));

    try ctx.write(p, header ++ usage ++ ",\"piZigCostKnown\":false}}\n" ++ mid ++ "e" ++ end);
    try expect(try field(try field(try jsonStats(ctx, p), "totals"), "cost") == .null);
    const changed = header ++ usage ++ ",\"piZigCostKnown\":false,\"piZigUsageKnown\":false}}\n" ++ mid;
    try ctx.write(p, changed ++ "e" ++ end);
    const unknown = try jsonStats(ctx, p);
    try expect(!try Case.truth(try field(unknown, "totals"), "usageComplete"));
    try expect(try tokens(unknown) == 44);
    try expect(!(try ctx.exists("sessions")));
    try ctx.write(p, changed ++ "unknown" ++ end);
    _ = try ctx.pi(&.{ "--session-stats", p }, .{ .mock = false, .success = false });
    for ([_][2][]const u8{ .{ "--list-branches", p }, .{ "--session-stats", p }, .{ "--session", p }, .{ "-p", "oops" }, .{ "--mode", "rpc" } }) |arg|
        _ = try ctx.pi(&.{ "--session-stats", p, arg[0], arg[1] }, .{ .mock = false, .success = false });
}

fn grouped(ctx: *Case) !void {
    const usage = "\"usage\":{\"input\":5,\"output\":3,\"cacheRead\":2,\"cacheWrite\":1,\"cost\":{\"input\":0.1,\"output\":0.2,\"cacheRead\":0,\"cacheWrite\":0,\"total\":0.3}}";
    const identity = "\"provider\":\"private_provider\",\"model\":\"private_model\",\"api\":";
    const assistant = "\"message\":{\"role\":\"assistant\",\"content\":\"hidden\",";
    const source = "{\"type\":\"session\",\"version\":3,\"id\":\"test\",\"cwd\":\"hidden\"}\n" ++
        "{\"type\":\"message\",\"id\":\"a\",\"parentId\":null," ++ assistant ++ identity ++ "\"chat\"," ++ usage ++ "}}\n" ++
        "{\"type\":\"message\",\"id\":\"b\",\"parentId\":null," ++ assistant ++ identity ++ "\"other\"," ++ usage ++ "}}\n" ++
        "{\"type\":\"usage\",\"id\":\"c\",\"parentId\":\"b\",\"note\":\"hidden\"," ++ identity ++ "\"chat\"," ++ usage ++ "}\n" ++
        "{\"type\":\"message\",\"id\":\"d\",\"parentId\":\"c\"," ++ assistant ++ identity ++ "\"other\"}}\n" ++
        "{\"type\":\"compaction\",\"id\":\"e\",\"parentId\":\"d\",\"firstKeptEntryId\":\"c\",\"summary\":\"hidden\",\"model\":\"\\u001b[2J\"," ++ usage ++ "}\n" ++
        "{\"type\":\"custom\",\"id\":\"f\",\"parentId\":\"e\",\"model\":\"hidden\"," ++ usage ++ "}\n";
    const p = "model-counts.jsonl";
    try ctx.write(p, source);
    const bare = try ctx.pi(&.{ "--session-stats", p, "--mode", "json" }, .{ .mock = false });
    try not(bare.stdout, "private");
    try not(bare.stderr, "private");
    const detail = try ctx.pi(&.{ "--by-model", "--session-stats", p, "--mode", "json" }, .{ .mock = false });
    try not(detail.stdout, "hidden");
    try not(detail.stderr, "hidden");
    const parsed = try ctx.parse(detail.stdout);
    try expect(Case.jsonEqual(try field(parsed, "file"), try ctx.parse(bare.stdout)));
    const groups = try field(parsed, "byModel");
    try expect(groups == .array and groups.array.items.len == 3);
    const one = groups.array.items[0];
    const two = groups.array.items[1];
    const unknown = groups.array.items[2];
    try eql("private_provider", try text(one, "provider"));
    try eql("chat", try text(one, "api"));
    try eql("private_model", try text(one, "model"));
    try expect(try tokens(one) == 22);
    try nearly(try field(one, "totals"), "cost", 0.6);
    try expect(try num(try field(one, "byKind"), "usage") == 1);
    try expect(try num(try field(two, "byKind"), "assistant") == 2);
    try expect(try field(try field(two, "totals"), "cost") == .null);
    try expect(!try Case.truth(try field(two, "totals"), "usageComplete"));
    try expect(try field(unknown, "model") == .null);
    try expect(try num(try field(unknown, "byKind"), "compaction") == 1);
    const plain = try ctx.pi(&.{ "--session-stats", p, "--by-model" }, .{ .mock = false });
    try has(plain.stdout, "model=private_model  tokens=22");
    try not(plain.stdout, "\x1b[2J");
    try eql(source, try ctx.read(p));
    _ = try ctx.pi(&.{ "--by-model", "--by-model", "--session-stats", p }, .{ .mock = false, .success = false });
    _ = try ctx.pi(&.{ "--by-model", "-p", "unrelated" }, .{ .mock = false, .success = false });
    try expect(!(try ctx.exists("sessions")));
}

fn details(ctx: *Case, p: []const u8, leaf: []const u8) !Json {
    return ctx.parse((try ctx.pi(&.{ "--session-stats", p, "--session-leaf", leaf, "--by-model", "--mode", "json" }, .{ .mock = false })).stdout);
}

fn ancestry(ctx: *Case) !void {
    const start = "{\"type\":\"session\",\"version\":";
    const head_end = ",\"id\":\"private\",\"cwd\":\".\"}\n" ++
        "{\"type\":\"message\",\"id\":\"a\",\"parentId\":null,\"message\":{\"role\":\"assistant\",\"model\":\"one\",\"usage\":{\"input\":8,\"output\":2}}}\n" ++
        "{\"type\":\"usage\",\"id\":\"b\",\"parentId\":\"";
    const tail = "\",\"model\":\"inactive\",\"usage\":{\"input\":100,\"output\":1}}\n" ++
        "{\"type\":\"usage\",\"id\":\"c\",\"parentId\":\"a\",\"model\":\"two\",\"usage\":{\"input\":4,\"output\":2}}\n";
    const compaction = "{\"type\":\"compaction\",\"id\":\"d\",\"parentId\":\"c\",\"model\":\"two\",\"usage\":{\"input\":1,\"output\":1}}\n";
    const p = "branches.jsonl";
    const input = start ++ "3" ++ head_end ++ "a" ++ tail ++ compaction;
    try ctx.write(p, input);
    const selected = try details(ctx, p, "d");
    const report = try field(selected, "file");
    try eql("ancestry", try text(report, "scope"));
    try expect(try num(report, "entries") == 3);
    try expect(try tokens(report) == 18);
    const groups = try field(selected, "byModel");
    try expect(groups == .array and groups.array.items.len == 2);
    try eql("one", try text(groups.array.items[0], "model"));
    try eql("two", try text(groups.array.items[1], "model"));
    try expect(try tokens(groups.array.items[1]) == 8);
    try expect(try tokens(try field(try details(ctx, p, "b"), "file")) == 111);
    try expect(try tokens(try field(try details(ctx, p, "a"), "file")) == 10);
    const plain = try ctx.pi(&.{ "--session-stats", p, "--session-leaf", "c" }, .{ .mock = false });
    try has(plain.stdout, "Selected ancestry");
    try has(plain.stdout, "Known tokens=16");
    try not(plain.stdout, "inactive");
    _ = try ctx.pi(&.{ "--session-stats", p, "--session-leaf", "missing" }, .{ .mock = false, .success = false });
    try eql(input, try ctx.read(p));
    try ctx.write(p, start ++ "3" ++ head_end ++ "missing" ++ tail);
    _ = try ctx.pi(&.{ "--session-stats", p, "--session-leaf", "c" }, .{ .mock = false, .success = false });
    try ctx.write(p, start ++ "1" ++ head_end ++ "a" ++ tail);
    try expect(try tokens(try field(try details(ctx, p, "legacy-2"), "file")) == 111);
    try ctx.write(p,
        \\{"type":"header","id":"native","cwd":".","tipId":"b"}
        \\{"type":"message","id":"a","role":"assistant","content":"","usage":{"input":5,"output":4}}
        \\{"type":"message","id":"b","role":"assistant","content":"","usage":{"input":8,"output":2}}
        \\{"type":"message","id":"z","parentId":"a","role":"assistant","content":"","piZigEntryKind":"replay"}
        \\
    );
    const replay = try field(try details(ctx, p, "z"), "file");
    try expect(try tokens(replay) == 9);
    try expect(try num(replay, "projectionEntries") == 1);
    try expect(!(try ctx.exists("sessions")));
}

fn seeded(ctx: *Case) !void {
    const path = "random-tree.jsonl";
    var gen = std.Random.DefaultPrng.init(11720261213);
    const random = gen.random();
    var ids: [80][]const u8 = undefined;
    var parent: [80]?usize = undefined;
    var encoded: [80][]const u8 = undefined;
    var missing: []const u8 = undefined;
    const names = [_][]const u8{ "group-0", "group-1", "group-2" };
    for (&ids, &parent, &encoded, 0..) |*id, *up, *row, n| {
        id.* = try std.fmt.allocPrint(ctx.a, "m{d}", .{n});
        up.* = if (n % 23 == 0) null else random.uintLessThan(usize, n);
        const meta = .{ .role = "assistant", .content = try std.fmt.allocPrint(ctx.a, "entry-{d}", .{n}), .model = names[n % names.len], .usage = .{ .input = n + 1, .output = n % 5 } };
        row.* = try serialize(ctx, .{ .type = "message", .id = id.*, .parentId = if (up.*) |i| ids[i] else null, .message = meta });
        if (n == 23) missing = try serialize(ctx, .{ .type = "message", .id = id.*, .message = meta });
    }
    const rest = try std.mem.join(ctx.a, "\n", &encoded);
    const root = "{\"type\":\"session\",\"id\":\"tree\",\"version\":3,\"cwd\":\".\"}\n";
    const input = try std.mem.concat(ctx.a, u8, &.{ root, rest });
    try ctx.write(path, input);
    var choices = [_]usize{ 0, 23, 79, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    var used: [80]bool = @splat(false);
    for (choices[3..]) |*out| {
        var drawn = random.uintLessThan(usize, ids.len);
        while (used[drawn]) drawn = random.uintLessThan(usize, ids.len);
        out.* = drawn;
        used[drawn] = true;
    }
    for (choices) |key| {
        var totals: [names.len]i64 = @splat(0);
        var chain: [80][]const u8 = undefined;
        var depth: usize = 0;
        var current: ?usize = key;
        while (current) |idx| {
            chain[depth] = ids[idx];
            depth += 1;
            totals[idx % names.len] += @intCast(idx + 1 + idx % 5);
            current = parent[idx];
        }
        const brief = try details(ctx, path, ids[key]);
        const stats = try field(brief, "file");
        try expect(try num(stats, "entries") == @as(i64, @intCast(depth)));
        var aggregate: i64 = 0;
        var group_count: usize = 0;
        for (totals) |n| {
            aggregate += n;
            if (n != 0) group_count += 1;
        }
        try expect(try tokens(stats) == aggregate);
        const groups = try field(brief, "byModel");
        try expect(groups == .array and groups.array.items.len == group_count);
        var seen: [names.len]bool = @splat(false);
        for (groups.array.items) |group| {
            const model = try text(group, "model");
            var found: ?usize = null;
            for (names, 0..) |known, i| if (Case.eql(model, known)) {
                found = i;
                break;
            };
            const i = found orelse return error.UnknownGroup;
            try expect(!seen[i] and totals[i] != 0 and try tokens(group) == totals[i]);
            seen[i] = true;
        }
        const projected = try ctx.pi(&.{ "--view-session", path, "--session-leaf", ids[key], "--mode", "json" }, .{ .mock = false });
        const rows = try ctx.jsonLines(projected.stdout);
        try expect(rows.len == depth);
        for (rows, 0..) |row, i| try eql(chain[depth - i - 1], try text(row, "entryId"));
    }
    try eql(input, try ctx.read(path));
    encoded[23] = missing;
    const broken = try std.mem.join(ctx.a, "\n", &encoded);
    for ([_]u8{ 2, 3 }) |v| {
        const header = try serialize(ctx, .{ .type = "session", .id = "tree", .version = v, .cwd = "." });
        try ctx.write(path, try std.mem.concat(ctx.a, u8, &.{ header, "\n", broken }));
        for ([_][]const u8{ "--list-branches", "--view-session", "--session-stats" }) |flag|
            _ = try ctx.pi(&.{ flag, path }, .{ .mock = false, .success = false });
        _ = try ctx.pi(&.{ "--session-stats", path, "--session-leaf", "m1" }, .{ .mock = false, .success = false });
    }
}
