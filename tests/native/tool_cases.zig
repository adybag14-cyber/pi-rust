//! Native checks of explicit tool grants, bounded shell and path handling.
const std = @import("std");
const builtin = @import("builtin");
const Case = @import("case.zig");

pub const cases = .{
    .{ "test_direct_rpc_shell_requires_opt_in_and_respects_tool_policy", grant },
    .{ "test_windows_normal_shell_child_telemetry_default_and_override", windowsEnv },
    .{ "test_direct_rpc_shell_is_private_by_default_and_validates_before_running", shellPrivacy },
    .{ "test_direct_rpc_shell_async_owns_request_until_eof", shellEof },
    .{ "test_direct_rpc_shell_async_abort_does_not_store_cancelled_output", shellAbort },
    .{ "test_legacy_rpc_works_and_rejects_invalid_or_exhausted_requests", legacyRpc },
    .{ "test_bounded_shell_and_invalid_tool_parameters", bounded },
    .{ "test_optional_output_deadline", shellTimeout },
    .{ "test_existing_directory_and_bad_parent_never_redirect_an_edit", badParent },
    .{ "test_dangling_parent_link_never_redirects_reads_or_edits", danglingParent },
    .{ "test_dangling_link_stops_variant_search_even_when_an_alternative_exists", danglingLeaf },
    .{ "test_windows_drive_aliases_resolve_attachments_in_the_same_fixture", driveAliases },
    .{ "test_leading_at_is_literal_in_file_tools_not_an_attachment", literalAt },
};

const echo = [_][]const u8{ "--no-session", "--rpc-shell" };

fn grant(ctx: *Case) !void {
    for ([_][]const []const u8{
        &.{},
        &.{ "--rpc-shell", "--no-tools" },
        &.{ "--rpc-shell", "--read-only", "--tools", "*" },
        &.{ "--rpc-shell", "--exclude-tools", "bash" },
        &.{ "--rpc-shell", "--tools", "read" },
    }) |flags| {
        const raw = try ctx.rpc(
            \\{"type":"bash","command":"echo harmless"}
            \\{"type":"abort_bash"}
            \\{"type":"get_messages"}
            \\
        , try std.mem.concat(ctx.a, []const u8, &.{ &.{"--no-session"}, flags }));
        try std.testing.expectEqual(@as(usize, 3), raw.len);
        try std.testing.expectEqualStrings("DirectShellDisabled", try Case.text(raw[0], "error"));
        try std.testing.expect(!(try Case.truth(try Case.data(raw[1]), "cancelled")));
        try std.testing.expectEqual(@as(usize, 0), try Case.count(try Case.data(raw[2]), "messages"));
    }
    _ = try ctx.pi(&.{ "--rpc-shell", "-p", "hello" }, .{ .success = false });
}

fn windowsEnv(ctx: *Case) !void {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const key = "POWERSHELL_TELEMETRY_OPTOUT";
    for ([_]?[]const u8{ null, "0", "1" }) |choice| {
        if (choice) |preferred| try ctx.env.put(key, preferred);
        const out = try ctx.rpc("{\"type\":\"bash\",\"command\":\"echo marker=%POWERSHELL_TELEMETRY_OPTOUT%\"}\n", &echo);
        try std.testing.expectEqual(@as(usize, 1), out.len);
        try Case.contains(try Case.text(try Case.data(out[0]), "output"), try std.fmt.allocPrint(ctx.a, "marker={s}", .{choice orelse "1"}));
        if (choice) |expected| try std.testing.expectEqualStrings(expected, ctx.env.get(key).?) else try std.testing.expect(ctx.env.get(key) == null);
    }
}

fn shellPrivacy(ctx: *Case) !void {
    const result = try ctx.rpc(
        \\{"type":"bash","command":"echo private-fixture"}
        \\{"type":"get_messages"}
        \\{"type":"bash","command":"echo included-fixture","excludeFromContext":false}
        \\{"type":"get_messages"}
        \\{"type":"get_state"}
        \\{"type":"bash","command":"echo ignored","excludeFromContext":1}
        \\{"type":"bash","command":"echo ignored\u0000invalid"}
        \\
    , &echo);
    try std.testing.expectEqual(@as(usize, 7), result.len);
    for ([_]usize{ 0, 2 }, [_][]const u8{ "private-fixture", "included-fixture" }) |i, marker| {
        const row = result[i];
        try std.testing.expect(try Case.truth(row, "success"));
        const data = try Case.data(row);
        try Case.contains(try Case.text(data, "output"), marker);
        try std.testing.expectEqual(@as(i64, 0), try Case.number(data, "exitCode"));
        try std.testing.expect(!(try Case.truth(data, "cancelled")));
        try std.testing.expect(!(try Case.truth(data, "truncated")));
    }
    try std.testing.expectEqual(@as(usize, 0), try Case.count(try Case.data(result[1]), "messages"));
    try std.testing.expectEqual(@as(usize, 1), try Case.count(try Case.data(result[3]), "messages"));
    const after = try std.json.Stringify.valueAlloc(ctx.a, result[3], .{});
    try Case.contains(after, "included-fixture");
    try Case.absent(after, "private-fixture");
    try std.testing.expect(!(try Case.truth(try Case.data(result[4]), "isBashRunning")));
    try std.testing.expectEqualStrings("ExpectedBoolean", try Case.text(result[5], "error"));
    try std.testing.expectEqualStrings("InvalidCommand", try Case.text(result[6], "error"));
}

fn shellEof(ctx: *Case) !void {
    const out = try ctx.rpc("{\"type\":\"bash\",\"command\":\"echo async-fixture\",\"id\":\"bg-id\"}\n", &.{ "--rpc-shell", "--rpc-async", "--no-session" });
    try std.testing.expectEqual(@as(usize, 1), out.len);
    try std.testing.expectEqualStrings("bg-id", try Case.text(out[0], "id"));
    try std.testing.expectEqualStrings("bash", try Case.text(out[0], "command"));
    try Case.contains(try Case.text(try Case.data(out[0]), "output"), "async-fixture");
}

fn shellAbort(ctx: *Case) !void {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const rows = try ctx.rpc(
        \\{"id":"child","type":"bash","command":"exec sleep 0.6","excludeFromContext":false}
        \\{"id":1,"type":"get_state"}
        \\{"id":2,"type":"abort_bash"}
        \\{"id":3,"type":"get_state"}
        \\{"id":4,"type":"get_messages"}
        \\
    , &.{ "--rpc-shell", "--rpc-async", "--no-session" });
    try std.testing.expectEqual(@as(usize, 5), rows.len);
    const pending = try byId(rows, "1");
    try std.testing.expect(try Case.truth(pending, "isBashRunning"));
    try std.testing.expect(!(try Case.truth(pending, "isStreaming")));
    try std.testing.expect(try Case.truth(try byId(rows, "2"), "cancelled"));
    try std.testing.expect(try Case.truth(try byId(rows, "child"), "cancelled"));
    try std.testing.expect(!(try Case.truth(try byId(rows, "3"), "isBashRunning")));
    try std.testing.expectEqual(@as(usize, 0), try Case.count(try byId(rows, "4"), "messages"));
}

fn byId(rows: []const Case.Json, id: []const u8) !Case.Json {
    for (rows) |row| {
        const actual = try Case.field(row, "id");
        const matches = switch (actual) {
            .string => Case.eql(actual.string, id),
            .integer => actual.integer == (std.fmt.parseInt(i64, id, 10) catch continue),
            else => false,
        };
        if (matches) return Case.data(row);
    }
    return error.MissingResponseId;
}

fn legacyRpc(ctx: *Case) !void {
    try ctx.answers(&.{"ok"});
    const replies = try ctx.rpc(
        \\{"method":"ping","id":12}
        \\{"method":"prompt","params":{"text":"hi"},"id":"a"}
        \\{"method":"prompt","params":"more","id":"b"}
        \\{"method":"quit","id":"c"}
        \\
    , &.{"--no-session"});
    try std.testing.expectEqual(@as(usize, 4), replies.len);
    try ctx.expectJson("{\"result\":\"pong\",\"id\":\"12\"}", replies[0]);
    try std.testing.expectEqualStrings("ok", try Case.text(replies[1], "result"));
    try std.testing.expectEqualStrings("MockExhausted", try Case.text(replies[2], "error"));
    try std.testing.expectEqualStrings("bye", try Case.text(replies[3], "result"));
}

pub const Call = struct { name: []const u8, args: []const u8 };

pub fn batch(ctx: *Case, calls: []const Call, flags: []const []const u8) ![]const Case.Json {
    const Form = struct { id: []const u8, name: []const u8, arguments: []const u8 };
    const items = try ctx.a.alloc(Form, calls.len);
    for (calls, items, 0..) |call, *item, i| {
        // Keep JSON arguments string-encoded to exercise the real decoder.
        item.* = .{ .name = call.name, .arguments = call.args, .id = try std.fmt.allocPrint(ctx.a, "{d}", .{i}) };
    }
    try ctx.answersValue(.{ .{ .content = "", .tool_calls = items }, .{ .content = "end" } });
    const argv = try std.mem.concat(ctx.a, []const u8, &.{ &.{ "--mode", "json", "--no-session" }, flags, &.{"process fixture"} });
    const out = try ctx.pi(argv, .{});
    return ctx.pick(try ctx.jsonLines(out.stdout), "type", "tool_result");
}

fn bounded(ctx: *Case) !void {
    const out = try batch(ctx, &.{
        .{ .name = "bash", .args = "{\"command\":\"echo fixture-text\",\"timeout\":5.5}" },
        .{ .name = "bash", .args = "{\"command\":\"echo invalid\",\"timeout\":0}" },
        .{ .name = "bash", .args = "{\"command\":\"echo invalid\\u0000suffix\"}" },
        .{ .name = "write", .args = "{\"path\":\"no.txt\\u0000ignored\",\"content\":\"ignored\"}" },
        .{ .name = "ls", .args = "{\"limit\":-1}" },
        .{ .name = "find", .args = "{\"path\":\"src\\u0000ignored\",\"pattern\":\"*\"}" },
    }, &.{ "--tools", "*" });
    try std.testing.expectEqual(@as(usize, 6), out.len);
    const text = try Case.text(out[0], "text");
    try Case.contains(text, "fixture-text");
    try Case.contains(text, "exit=0");
    try Case.contains(try Case.text(out[1], "text"), "timeout");
    for (out[1..]) |result| try std.testing.expect(try Case.truth(result, "isError"));
    try std.testing.expect(!(try ctx.exists("no.txt")));
}

fn shellTimeout(ctx: *Case) !void {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const out = try batch(ctx, &.{.{ .name = "bash", .args = "{\"command\":\"exec sleep 0.35\",\"timeout\":0.05}" }}, &.{});
    try std.testing.expectEqual(@as(usize, 1), out.len);
    try std.testing.expect(try Case.truth(out[0], "isError"));
    try Case.contains(try Case.text(out[0], "text"), "timeout");
}

fn editArg(ctx: *Case, path: []const u8) ![]const u8 {
    return std.json.Stringify.valueAlloc(ctx.a, .{ .path = path, .oldText = "protected", .newText = "wrong" }, .{});
}

fn readArg(ctx: *Case, path: []const u8) ![]const u8 {
    return std.json.Stringify.valueAlloc(ctx.a, .{ .path = path }, .{});
}

fn badParent(ctx: *Case) !void {
    try ctx.write("item name", "protected");
    try ctx.makeDir("item\u{3000}name");
    try ctx.write("dir name/child", "protected");
    try ctx.write("dir name/sub/child", "protected");
    try ctx.write("dir\u{00a0}name", "not a directory");
    for ([_][]const u8{ "item\u{3000}name", "dir\u{00a0}name/child", "dir\u{00a0}name/sub/child" }) |name| {
        const out = try batch(ctx, &.{.{ .name = "edit", .args = try editArg(ctx, name) }}, &.{});
        try std.testing.expectEqual(@as(usize, 1), out.len);
        try std.testing.expect(try Case.truth(out[0], "isError"));
    }
    for ([_][]const u8{ "item name", "dir name/child", "dir name/sub/child" }) |file|
        try std.testing.expectEqualStrings("protected", try ctx.read(file));
}

fn danglingParent(ctx: *Case) !void {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    try ctx.write("dir name/sub/child", "protected");
    try ctx.dir.symLink(ctx.io, "no-such-target", "dir\u{00a0}name", .{ .is_directory = true });
    const missing = "dir\u{00a0}name/sub/child";
    const out = try batch(ctx, &.{
        .{ .name = "read", .args = try readArg(ctx, missing) },
        .{ .name = "edit", .args = try editArg(ctx, missing) },
    }, &.{});
    try std.testing.expectEqual(@as(usize, 2), out.len);
    try std.testing.expect(try Case.truth(out[0], "isError"));
    try std.testing.expect(try Case.truth(out[1], "isError"));
    try Case.absent(try Case.text(out[0], "text"), "protected");
    var link: [512]u8 = undefined;
    const copied = try ctx.dir.readLink(ctx.io, "dir\u{00a0}name", &link);
    try std.testing.expectEqualStrings("no-such-target", link[0..copied]);
    try std.testing.expectEqualStrings("protected", try ctx.read("dir name/sub/child"));
}

fn danglingLeaf(ctx: *Case) !void {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    try ctx.write("item name", "protected");
    const leaf = "item\u{00a0}name";
    try ctx.dir.symLink(ctx.io, "not there", leaf, .{});
    const out = try batch(ctx, &.{
        .{ .name = "read", .args = try readArg(ctx, leaf) },
        .{ .name = "edit", .args = try editArg(ctx, leaf) },
    }, &.{});
    try std.testing.expectEqual(@as(usize, 2), out.len);
    try std.testing.expect(try Case.truth(out[0], "isError"));
    try std.testing.expect(try Case.truth(out[1], "isError"));
    var link: [512]u8 = undefined;
    const copied = try ctx.dir.readLink(ctx.io, leaf, &link);
    try std.testing.expectEqualStrings("not there", link[0..copied]);
    try std.testing.expectEqualStrings("protected", try ctx.read("item name"));
}

fn driveAliases(ctx: *Case) !void {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    try ctx.write("drive alias.txt", "resolved");
    const path = try ctx.path("drive alias.txt");
    const colon = std.mem.indexOfScalar(u8, path, ':') orelse return error.NoFixtureDriveLetter;
    const suffix = try std.mem.concat(ctx.a, u8, &.{ path[0..colon], path[colon + 1 ..] });
    std.mem.replaceScalar(u8, @constCast(suffix), '\\', '/');
    for ([_][]const u8{ "/", "/mnt/", "/cygdrive/" }) |prefix| {
        try ctx.write("answers.json", "[{\"expect\":{\"last_contains\":\"resolved\"},\"content\":\"ok\"}]");
        const arg = try std.fmt.allocPrint(ctx.a, "@{s}{s}", .{ prefix, suffix });
        const out = try ctx.pi(&.{ "-p", "--no-session", arg, "check" }, .{});
        try std.testing.expectEqualStrings("ok", std.mem.trim(u8, out.stdout, " \t\r\n"));
    }
}

fn literalAt(ctx: *Case) !void {
    try ctx.write("@types/global.d.ts", "target");
    const out = try batch(ctx, &.{
        .{ .name = "read", .args = "{\"path\":\"@types/global.d.ts\"}" },
        .{ .name = "edit", .args = "{\"path\":\"@types/global.d.ts\",\"oldText\":\"target\",\"newText\":\"updated\"}" },
        .{ .name = "write", .args = "{\"path\":\"@types/new.d.ts\",\"content\":\"new\"}" },
    }, &.{});
    try std.testing.expectEqual(@as(usize, 3), out.len);
    try Case.contains(try Case.text(out[0], "text"), "target");
    try std.testing.expect(!(try Case.truth(out[1], "isError")));
    try std.testing.expect(!(try Case.truth(out[2], "isError")));
    try std.testing.expectEqualStrings("updated", try ctx.read("@types/global.d.ts"));
    try std.testing.expectEqualStrings("new", try ctx.read("@types/new.d.ts"));
    try std.testing.expect(!(try ctx.exists("types")));
}
