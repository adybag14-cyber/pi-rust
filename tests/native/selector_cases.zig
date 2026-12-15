//! Independent selector order, unicode/regex semantics and privacy scope.
const std = @import("std");
const Case = @import("case.zig");
const Io = std.Io;
const Json = Case.Json;
const enc = @import("history_cases.zig").enc;
const joined = @import("history_cases.zig").joined;
const expect = std.testing.expect;
const eql = std.testing.expectEqualStrings;
const text = Case.text;
const field = Case.field;
const num = Case.number;
const not = Case.absent;
const truth = Case.truth;

pub const cases = .{
    .{ "test_selector_search_ranking_phrase_regex_and_private_boundaries", selector },
    .{ "test_selector_unicode_terms_keep_phrase_rank_and_scope", unicodeSelector },
};
const scope = "t-a-s-k";

fn rows(ctx: *Case, options: []const []const u8) ![]const Json {
    const argv = try std.mem.concat(ctx.a, []const u8, &.{ &.{ "--mode", "json" }, options });
    const result = try ctx.pi(argv, .{ .mock = false, .cwd = scope });
    try not(result.stderr, "partial session scan");
    return ctx.jsonLines(result.stdout);
}

fn wantIds(data: []const Json, expected: []const []const u8) !void {
    try expect(data.len == expected.len);
    for (data, expected) |row, id| try eql(id, try text(row, "id"));
}

fn check(ctx: *Case, find: []const u8, extra: []const []const u8, expected: []const []const u8) !void {
    const args = try std.mem.concat(ctx.a, []const u8, &.{ &.{ "--selector-query", find }, extra });
    try wantIds(try rows(ctx, args), expected);
}

fn score(row: Json) !f64 {
    const value = try field(row, "selectorScore");
    return switch (value) {
        .integer => @floatFromInt(value.integer),
        .float => value.float,
        else => error.BadSelectorScore,
    };
}

fn selector(ctx: *Case) !void {
    try ctx.makeDir(scope);
    const cwd = try ctx.path(scope);
    var z: usize = 0;
    for (cwd) |c| if (std.ascii.toLower(c) == 'z') {
        z += 1;
    };
    const extra = try ctx.a.alloc(u8, z);
    @memset(extra, 'z');
    const marker = try std.mem.concat(ctx.a, u8, &.{ "zzxzzx241zzxzzx", extra });
    const task = try std.mem.concat(ctx.a, u8, &.{ "task-", marker });
    const spread = try ctx.a.alloc(u8, marker.len * 2 - 1);
    for (marker, 0..) |c, i| {
        spread[2 * i] = c;
        if (i + 1 < marker.len) spread[2 * i + 1] = '-';
    }
    const records = [_]struct { key: []const u8, name: ?[]const u8, body: []const u8 }{
        .{ .key = "by-name", .name = try std.mem.concat(ctx.a, u8, &.{ try std.ascii.allocUpperString(ctx.a, marker), " ", task }), .body = "node\n\n  cve discussed" },
        .{ .key = "in-body", .name = "Other", .body = try std.mem.concat(ctx.a, u8, &.{ "node cve: ", marker }) },
        .{ .key = "deep", .name = null, .body = try std.mem.concat(ctx.a, u8, &.{ "filler " ** 250, marker, " more" }) },
        .{ .key = "scattered", .name = spread, .body = "node" },
        .{ .key = try std.mem.concat(ctx.a, u8, &.{ "id-", spread }), .name = null, .body = "node else" },
    };
    var files: [records.len][]const u8 = undefined;
    var bytes: [records.len][]const u8 = undefined;
    for (records, &files, &bytes, 0..) |item, *file, *before, i| {
        file.* = try std.fmt.allocPrint(ctx.a, "sessions/{s}.jsonl", .{item.key});
        const header = if (item.name) |name| try enc(ctx, .{ .type = "header", .id = item.key, .cwd = cwd, .name = name }) else try enc(ctx, .{ .type = "header", .id = item.key, .cwd = cwd });
        const body = try enc(ctx, .{ .type = "message", .id = "m1", .role = "user", .parentId = null, .content = item.body });
        before.* = try joined(ctx, file.*, &.{
            header, body,
            \\{"type":"message","id":"m2","role":"assistant","parentId":"m1","content":"private-inactive"}
            \\{"type":"message","id":"m3","role":"tool","parentId":"m1","content":"private-tool"}
            \\{"type":"message","id":"m4","role":"user","parentId":"m3","content":"/login fake private-login"}
            \\{"type":"message","id":"m5","role":"assistant","parentId":"m4","content":"cve common-response"}
        });
        try ctx.setSeconds(file.*, 1_710_000_000 + @as(i64, @intCast(i)));
    }
    try check(ctx, marker, &.{}, &.{ "scattered", "deep", "in-body", "by-name" });
    const ranked = try rows(ctx, &.{ "--selector-query", marker, "--session-relevance" });
    try wantIds(ranked, &.{ "by-name", "deep", "in-body", "scattered" });
    const first = try score(ranked[0]);
    const second = try score(ranked[1]);
    const third = try score(ranked[2]);
    const last = try score(ranked[3]);
    try expect(first < second and second == third and third < last);
    for (ranked) |row| try expect(row == .object and row.object.get("match") == null and row.object.get("firstMessage") == null);
    const quoted = try std.mem.concat(ctx.a, u8, &.{ "\"", marker, "\"" });
    const task_phrase = try std.mem.concat(ctx.a, u8, &.{ task, " \"node cve\"" });
    try check(ctx, quoted, &.{"--named-only"}, &.{ "in-body", "by-name" });
    try check(ctx, "\"node cve\"", &.{}, &.{ "in-body", "by-name" });
    try check(ctx, "task \"node cve\"", &.{}, &.{ "in-body", "by-name" });
    try check(ctx, task_phrase, &.{}, &.{"by-name"});
    try check(ctx, "re:\\bNODE\\s+cve\\b", &.{}, &.{ "in-body", "by-name" });
    try check(ctx, "re:private-(inactive|tool|login)", &.{}, &.{});
    try expect((try rows(ctx, &.{ "--search-sessions", "\"node cve\"" })).len == 0);
    try check(ctx, try std.mem.concat(ctx.a, u8, &.{ "re:^", marker }), &.{"--session-relevance"}, &.{"by-name"});
    try check(ctx, try std.mem.concat(ctx.a, u8, &.{ quoted, " \"common-response\"" }), &.{}, &.{ "deep", "in-body", "by-name" });
    for ([_][]const []const u8{
        &.{ "--selector-query", "re:[" }, &.{ "--selector-query", "re:" },                          &.{ "--selector-query", "a " ** 17 },
        &.{"--named-only"},               &.{ "--session-relevance", "--search-sessions", marker }, &.{ "--selector-query", marker, "--search-sessions", marker },
    }) |argv| _ = try ctx.pi(argv, .{ .mock = false, .success = false, .cwd = scope });
    const requests = try std.mem.join(ctx.a, "\n", &.{
        try enc(ctx, .{ .type = "search_sessions", .mode = "selector", .order = "relevance", .query = marker }),
        try enc(ctx, .{ .type = "search_sessions", .mode = "selector", .order = "relevance", .query = marker, .namedOnly = true }),
        try enc(ctx, .{ .type = "search_sessions", .mode = "selector", .order = "relevance", .query = marker, .namedOnly = "yes" }),
        try enc(ctx, .{ .type = "search_sessions", .mode = "other", .order = "relevance", .query = marker }),
        try enc(ctx, .{ .type = "search_sessions", .mode = "selector", .order = "bad", .query = marker }),
        "{\"type\":\"get_state\"}",
        "",
    });
    const out = try ctx.pi(&.{ "--mode", "rpc", "--session-id", "selector-control", "--no-tools" }, .{ .input = requests, .cwd = scope });
    const reply = try ctx.jsonLines(out.stdout);
    try expect(reply.len == 6);
    const direct = try field(try Case.data(reply[0]), "sessions");
    try expect(direct == .array and direct.array.items.len == ranked.len);
    for (ranked, direct.array.items) |old, new| try expect(Case.jsonEqual(old, new));
    const chosen = try field(try Case.data(reply[1]), "sessions");
    try expect(chosen == .array);
    try wantIds(chosen.array.items, &.{ "by-name", "in-body", "scattered" });
    for (reply[2..5], [_][]const u8{ "ExpectedBoolean", "InvalidSearchMode", "InvalidSearchOrder" }) |row, tag| try eql(tag, try text(row, "error"));
    try expect(try num(try Case.data(reply[5]), "messageCount") == 0);
    try not(try enc(ctx, reply[0..2]), "private-");
    for (files, bytes) |name, initial| try eql(initial, try ctx.read(name));
}

fn unicodeSelector(ctx: *Case) !void {
    try ctx.makeDir(scope);
    const cwd = try ctx.path(scope);
    const records = [_]struct { id: []const u8, title: []const u8, dir: []const u8, primary: []const u8, hidden: bool, last_parent: []const u8, last: []const u8 }{
        .{ .id = "by-name-u", .title = "ÉTOILE\u{202f}ΟΔΟΣ note", .dir = cwd, .primary = "normal question", .hidden = false, .last_parent = "p", .last = "KELVIN plus extra" },
        .{ .id = "body-u", .title = "Other account", .dir = cwd, .primary = "ÉTOILE\u{3000}\t  ΟΔΟΣ — KELVIN", .hidden = false, .last_parent = "p", .last = "body filler" },
        .{ .id = "split-u", .title = "Split only", .dir = cwd, .primary = "ÉTOILE", .hidden = false, .last_parent = "p", .last = "ΟΔΟΣ KELVIN" },
        .{ .id = "hidden-u", .title = "Hidden only", .dir = cwd, .primary = "ÉTOILE ΟΔΟΣ", .hidden = true, .last_parent = "p", .last = "KELVIN" },
        .{ .id = "inactive-u", .title = "Old branch only", .dir = cwd, .primary = "ÉTOILE ΟΔΟΣ", .hidden = false, .last_parent = "root", .last = "KELVIN" },
        .{ .id = "foreign-u", .title = "Other project", .dir = ctx.root, .primary = "ÉTOILE ΟΔΟΣ", .hidden = false, .last_parent = "p", .last = "KELVIN" },
    };
    var files: [records.len][]const u8 = undefined;
    var bytes: [records.len][]const u8 = undefined;
    for (records, &files, &bytes, 0..) |record, *file, *before, i| {
        file.* = try std.fmt.allocPrint(ctx.a, "sessions/{s}.jsonl", .{record.id});
        before.* = try joined(ctx, file.*, &.{
            try enc(ctx, .{ .type = "header", .id = record.id, .name = record.title, .cwd = record.dir }),
            "{\"type\":\"message\",\"id\":\"root\",\"role\":\"user\",\"parentId\":null,\"content\":\"ordinary opening\"}",
            try enc(ctx, .{ .type = "message", .id = "p", .role = if (record.hidden) "custom" else "user", .display = false, .parentId = "root", .content = record.primary }),
            try enc(ctx, .{ .type = "message", .id = "q", .role = "assistant", .parentId = record.last_parent, .content = record.last }),
        });
        try ctx.setSeconds(file.*, 1_710_000_000 + @as(i64, @intCast(i)));
    }
    const query = "\"étoile οδος\" kelvin";
    try check(ctx, query, &.{}, &.{ "body-u", "by-name-u" });
    const ranked = try rows(ctx, &.{ "--selector-query", query, "--session-relevance" });
    try wantIds(ranked, &.{ "by-name-u", "body-u" });
    try expect((try score(ranked[0])) < (try score(ranked[1])));
    for (ranked) |row| try expect(row == .object and row.object.get("match") == null and row.object.get("firstMessage") == null);
    try check(ctx, "re:kelvin", &.{}, &.{});
    const requests = try std.mem.join(ctx.a, "\n", &.{
        try enc(ctx, .{ .type = "search_sessions", .mode = "selector", .order = "relevance", .query = query }),
        "{\"type\":\"get_state\"}",
        "",
    });
    const out = try ctx.pi(&.{ "--mode", "rpc", "--session-id", "unicode-selector-control", "--no-tools" }, .{ .input = requests, .cwd = scope });
    const reply = try ctx.jsonLines(out.stdout);
    try expect(reply.len == 2);
    const direct = try field(try Case.data(reply[0]), "sessions");
    try expect(direct == .array and direct.array.items.len == ranked.len);
    for (ranked, direct.array.items) |old, new| try expect(Case.jsonEqual(old, new));
    try expect(try num(try Case.data(reply[1]), "messageCount") == 0);
    try not(out.stdout, "body filler");
    for (files, bytes) |path, original| try eql(original, try ctx.read(path));
}
