//! Private custom context stays out of display and commands, including
//! during compaction, archive round-trip and derived local session replay.
const std = @import("std");
const Case = @import("case.zig");
const enc = @import("history_cases.zig").enc;
const joined = @import("history_cases.zig").joined;
const expect = std.testing.expect;
const eql = std.testing.expectEqualStrings;
const text = Case.text;
const field = Case.field;
const num = Case.number;
const truth = Case.truth;
const at = Case.at;
const has = Case.contains;
const not = Case.absent;
const secret = "private-extension-body";

pub const cases = .{
    .{ "test_pi_hidden_custom_context_survives_archives_but_is_not_a_user_draft", hidden },
    .{ "test_custom_display_is_strict_and_hidden_text_cannot_escape_via_compaction", compact },
};

fn hidden(ctx: *Case) !void {
    const p = "sessions/extension.jsonl";
    const original = try joined(ctx, p, &.{
        try enc(ctx, .{ .type = "session", .version = 3, .id = "extension", .cwd = ctx.root }),
        \\{"type":"custom_message","id":"c","parentId":null,"customType":"test:hidden","display":false,"content":"private-extension-body","details":{"extra":"ignored-metadata"}}
        \\{"type":"message","id":"d","parentId":"c","message":{"role":"custom","customType":"test:public","display":true,"content":[{"type":"text","text":"extension notice"}]}}
        \\{"type":"message","id":"u","parentId":"d","message":{"role":"user","content":"real user"}}
    });
    const no_leak = try ctx.pi(&.{ "--search-sessions", "private-extension", "--mode", "json" }, .{ .mock = false });
    try eql("", no_leak.stdout);
    const current = try ctx.pi(&.{ "--search-sessions", "extension notice", "--session-previews", "--mode", "json" }, .{ .mock = false });
    try eql("real user", try text(try ctx.parse(current.stdout), "firstMessage"));
    const projected = (try ctx.pi(&.{ "--view-session", p, "--mode", "json" }, .{ .mock = false })).stdout;
    const rows = try ctx.jsonLines(projected);
    try expect(rows.len == 3);
    for (rows, [_][]const u8{ "custom", "custom", "user" }) |row, role| try eql(role, try text(row, "role"));
    try eql("custom", try text(rows[0], "omitted"));
    try not(projected, secret);
    try eql("extension notice", try text(rows[1], "text"));
    const reply = try ctx.rpc(
        \\{"type":"get_messages"}
        \\{"type":"get_fork_messages"}
        \\{"type":"get_session_stats"}
        \\{"type":"fork","entryId":"c"}
        \\
    , &.{ "--no-session", "--session", p });
    try expect(reply.len == 4);
    const messages = try field(try Case.data(reply[0]), "messages");
    const first = try at(messages, 0);
    try expect(!try truth(first, "display"));
    try expect(try truth(try at(messages, 1), "display"));
    try eql("test:hidden", try text(first, "customType"));
    try eql(secret, try text(try at(try field(first, "content"), 0), "text"));
    try ctx.expectJson("[{\"entryId\":\"u\",\"text\":\"real user\"}]", try field(try Case.data(reply[1]), "messages"));
    try expect(try num(try Case.data(reply[2]), "userMessages") == 1);
    try expect(!try truth(reply[3], "success"));
    _ = try ctx.pi(&.{ "--export-jsonl", p, "roundtrip.jsonl" }, .{ .mock = false });
    try eql(projected, (try ctx.pi(&.{ "--view-session", "roundtrip.jsonl", "--mode", "json" }, .{ .mock = false })).stdout);
    try not(try ctx.read("roundtrip.jsonl"), "ignored-metadata");
    _ = try ctx.pi(&.{ "--export", p, "custom.html" }, .{ .mock = false });
    const page = try ctx.read("custom.html");
    try not(page, secret);
    try has(page, "extension notice");
    const repl = try ctx.pi(&.{ "-i", "--no-session", "--session", p }, .{ .input = "/tree\n/session history\n/quit\n" });
    try not(repl.stdout, secret);
    try not(repl.stderr, secret);
    try ctx.answersValue(.{.{ .content = "continued", .expect = .{ .roles = .{ "system", "user", "user", "user", "user" } } }});
    _ = try ctx.pi(&.{ "--session", p, "-p", "continue" }, .{});
    try eql(original, try ctx.read(p));
    const copies = try ctx.sessionFiles();
    try expect(copies.len == 2);
    var found: ?[]const u8 = null;
    for (copies) |copy| {
        if (Case.eql(std.fs.path.basename(copy), "extension.jsonl")) continue;
        try expect(found == null);
        found = copy;
    }
    const target = found orelse return error.MissingDerivedSession;
    const saved = try ctx.jsonLines(try ctx.read(target));
    try expect(saved.len > 1);
    try eql("custom", try text(saved[1], "role"));
    try eql("test:hidden", try text(saved[1], "customType"));
    try expect(!try truth(saved[1], "display"));
    const replay = try ctx.pi(&.{ "--view-session", target }, .{ .mock = false });
    try not(replay.stdout, secret);
    try has(replay.stdout, "extension notice");
}

fn compact(ctx: *Case) !void {
    const path = "sessions/compact.jsonl";
    const header = try enc(ctx, .{ .type = "header", .id = "compact", .cwd = ctx.root });
    const row_prefix = "{\"type\":\"message\",\"role\":\"custom\",\"display\":";
    const row_suffix = ",\"id\":\"c\",\"parentId\":null,\"content\":\"" ++ secret ++ "\"}";
    _ = try joined(ctx, path, &.{ header, row_prefix ++ "\"true\"" ++ row_suffix });
    _ = try ctx.pi(&.{ "--view-session", path }, .{ .mock = false, .success = false });
    var rows: [14][]const u8 = undefined;
    rows[0] = header;
    rows[1] = row_prefix ++ "false" ++ row_suffix;
    var parent: []const u8 = "c";
    for (rows[2..], 0..) |*row, n| {
        const id = try std.fmt.allocPrint(ctx.a, "n{d}", .{n});
        row.* = try enc(ctx, .{ .type = "message", .id = id, .parentId = parent, .role = "user", .content = "public" });
        parent = id;
    }
    _ = try joined(ctx, path, &rows);
    const output = try ctx.rpc("{\"type\":\"compact\",\"customInstructions\":\"" ++ secret ++ "\"}\n{\"type\":\"get_messages\"}\n", &.{ "--session", path });
    const matches = try ctx.pick(output, "command", "compact");
    try expect(matches.len == 1 and try truth(matches[0], "success"));
    const rendered = try enc(ctx, output);
    try has(rendered, "Compacted conversation summary");
    try not(rendered, secret);
}
