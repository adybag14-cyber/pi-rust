//! Exact pinned RPC request and success shapes plus semantic event checks.
const std = @import("std");
const Case = @import("case.zig");
const pixel = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";
const image = "{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"" ++ pixel ++ "\"}";
pub const cases = .{.{ "test_pinned_pi_rpc_commands_round_trip", roundTrip }};

fn matches(ctx: *Case, value: Case.Json, kind: []const u8) anyerror!bool {
    if (std.mem.endsWith(u8, kind, " | null"))
        return value == .null or try matches(ctx, value, kind[0 .. kind.len - " | null".len]);
    if (std.mem.endsWith(u8, kind, "[]")) {
        if (value != .array) return false;
        for (value.array.items) |item| if (!(try matches(ctx, item, kind[0 .. kind.len - 2]))) return false;
        return true;
    }
    if (Case.eql(kind, "Array<{ entryId: string; text: string }>")) {
        if (value != .array) return false;
        for (value.array.items) |item| {
            if (item != .object or (item.object.get("entryId") orelse .null) != .string or
                (item.object.get("text") orelse .null) != .string) return false;
        }
        return true;
    }
    if (std.mem.startsWith(u8, kind, "\"")) {
        var words = std.mem.splitSequence(u8, kind, " | ");
        while (words.next()) |word| if (Case.jsonEqual(value, try ctx.parse(word))) return true;
        return false;
    }
    for ([_][]const u8{ "string", "ThinkingLevel", "PromptDisposition", "QueuedInputDisposition" }) |spelling|
        if (Case.eql(kind, spelling)) return value == .string;
    if (Case.eql(kind, "boolean")) return value == .bool;
    if (Case.eql(kind, "number")) return value == .integer or value == .float;
    for ([_][]const u8{ "ImageContent", "SessionEntry", "SessionTreeNode", "AgentMessage", "Model<any>", "RpcSlashCommand" }) |spelling|
        if (Case.eql(kind, spelling)) return value == .object;
    std.debug.print("unreviewed wire type: {s}\n", .{kind});
    return error.UnreviewedWireType;
}

fn shape(ctx: *Case, value: Case.Json, schema: Case.Json, complete: bool) !void {
    if (value != .object) return error.ExpectedWireObject;
    if (schema == .string) {
        for ([_][]const u8{ "Model<any>", "BashResult", "CompactionResult", "SessionStats" }) |known|
            if (Case.eql(known, schema.string)) return;
        return error.UnreviewedWireObject;
    }
    if (schema != .object) return error.ExpectedSchemaObject;
    if (complete) try std.testing.expectEqual(schema.object.count() + 2, value.object.count());
    for (schema.object.keys(), schema.object.values()) |declaration, kind| {
        const optional = std.mem.endsWith(u8, declaration, "?");
        const name = if (optional) declaration[0 .. declaration.len - 1] else declaration;
        const field = value.object.get(name) orelse {
            if (optional and !complete) continue;
            std.debug.print("missing wire field: {s}\n", .{name});
            return error.MissingWireField;
        };
        if (!(try matches(ctx, field, try Case.jsonText(kind)))) {
            std.debug.print("incorrect native wire shape: {s} requires {s}\n", .{ name, try Case.jsonText(kind) });
            return error.WrongWireFieldType;
        }
    }
}

const Request = struct { command: []const u8, body: []const u8 = "" };
const commands = [_]Request{
    .{ .command = "steer", .body = ",\"message\":\"clear me\",\"images\":[" ++ image ++ "]" },
    .{ .command = "follow_up", .body = ",\"message\":\"clear me too\",\"images\":[" ++ image ++ "]" },
    .{ .command = "clear_queue" },
    .{ .command = "abort" },
    .{ .command = "abort_retry" },
    .{ .command = "abort_bash" },
    .{ .command = "set_auto_compaction", .body = ",\"enabled\":true" },
    .{ .command = "set_auto_retry", .body = ",\"enabled\":false" },
    .{ .command = "set_steering_mode", .body = ",\"mode\":\"all\"" },
    .{ .command = "set_follow_up_mode", .body = ",\"mode\":\"one-at-a-time\"" },
    .{ .command = "set_model", .body = ",\"provider\":\"mock\",\"modelId\":\"mock\"" },
    .{ .command = "cycle_model" },
    .{ .command = "get_available_models" },
    .{ .command = "get_available_thinking_levels" },
    .{ .command = "set_thinking_level", .body = ",\"level\":\"low\"" },
    .{ .command = "cycle_thinking_level" },
    .{ .command = "get_commands" },
    .{ .command = "set_session_name", .body = ",\"name\":\"Protocol test\"" },
    .{ .command = "get_state" },
    .{ .command = "prompt", .body = ",\"message\":\"test\",\"images\":[" ++ image ++ "],\"streamingBehavior\":\"steer\"" },
    .{ .command = "get_last_assistant_text" },
    .{ .command = "get_messages" },
    .{ .command = "get_tree" },
    .{ .command = "get_entries", .body = ",\"since\":\"m1\"" },
    .{ .command = "get_session_stats" },
    .{ .command = "get_fork_messages" },
    .{ .command = "bash", .body = ",\"command\":\"echo rpc-fixture\",\"excludeFromContext\":true" },
    .{ .command = "export_html", .body = ",\"outputPath\":\"rpc.html\"" },
    .{ .command = "compact", .body = ",\"customInstructions\":\"one\"" },
    .{ .command = "clone" },
    .{ .command = "switch_session", .body = ",\"sessionPath\":\"seed.jsonl\"" },
    .{ .command = "fork", .body = ",\"entryId\":\"m3\"" },
    .{ .command = "new_session", .body = ",\"parentSession\":\"seed.jsonl\"" },
};

fn byCommand(responses: []const Case.Json, command: []const u8) !Case.Json {
    for (responses) |row| if (Case.eql(try Case.text(row, "command"), command)) return Case.data(row);
    return error.MissingWireResponse;
}

fn roundTrip(ctx: *Case) !void {
    const fixture = try ctx.parse(@embedFile("rpc-contract-pin"));
    const fixture_commands = (try Case.field(fixture, "commands")).array.items;
    const wire = (try Case.field(fixture, "wire")).object;
    try std.testing.expectEqual(@as(usize, 33), commands.len);
    try std.testing.expectEqual(commands.len, fixture_commands.len);
    try std.testing.expectEqual(commands.len, wire.count());
    for (fixture_commands) |command| {
        const name = try Case.jsonText(command);
        var count: usize = 0;
        for (commands) |known| if (Case.eql(name, known.command)) {
            count += 1;
        };
        try std.testing.expectEqual(@as(usize, 1), count);
    }
    _ = try ctx.pi(&.{ "--session", "seed.jsonl", "-i" }, .{ .input = "one\ntwo\nthree\nfour\n/quit\n" });
    const seed = try ctx.read("seed.jsonl");

    var input = std.Io.Writer.Allocating.init(ctx.a);
    defer input.deinit();
    for (commands) |item| {
        try input.writer.print("{{\"type\":\"{s}\",\"id\":\"case-{s}\"{s}}}\n", .{ item.command, item.command, item.body });
    }
    const before = try ctx.jsonLines(input.written());
    const events = try ctx.rpc(input.written(), &.{ "--session", "seed.jsonl", "--no-session", "--rpc-shell" });
    try Case.absent(try std.json.Stringify.valueAlloc(ctx.a, events, .{}), pixel);
    const responses = try ctx.pick(events, "type", "response");
    try std.testing.expectEqual(commands.len, responses.len);
    for (events) |event| {
        try std.testing.expect(!Case.eql(try Case.text(event, "type"), "error"));
        if (event.object.get("success")) |ok| try std.testing.expect(ok == .bool and ok.bool);
    }
    for (before, responses, commands) |request, reply, decl| {
        try std.testing.expectEqualStrings(decl.command, try Case.text(reply, "command"));
        try std.testing.expectEqualStrings(try Case.text(request, "id"), try Case.text(reply, "id"));
        const spec = wire.get(decl.command) orelse return error.MissingWireDeclaration;
        try shape(ctx, request, try Case.field(spec, "request"), true);
        try std.testing.expect(try Case.truth(reply, "success"));
        if (spec.object.get("data")) |expect| {
            const result = try Case.data(reply);
            if (result == .null) try std.testing.expect((spec.object.get("nullable") orelse .null) == .bool and
                spec.object.get("nullable").?.bool) else try shape(ctx, result, expect, false);
        }
    }

    const state = try byCommand(responses, "get_state");
    try std.testing.expect(try Case.truth(state, "autoCompactionEnabled"));
    try std.testing.expect(!(try Case.truth(state, "autoRetryEnabled")));
    try std.testing.expectEqualStrings("Protocol test", try Case.text(state, "sessionName"));
    try std.testing.expectEqualStrings("all", try Case.text(state, "steeringMode"));
    try std.testing.expectEqualStrings("one-at-a-time", try Case.text(state, "followUpMode"));
    for ([_][]const u8{ "steer", "follow_up" }) |kind|
        try std.testing.expectEqualStrings("queued", try Case.text(try byCommand(responses, kind), "disposition"));
    const clear = try byCommand(responses, "clear_queue");
    try ctx.expectJson("[\"clear me\"]", try Case.field(clear, "steering"));
    try ctx.expectJson("[\"clear me too\"]", try Case.field(clear, "followUp"));
    for ([_][]const u8{ "new_session", "clone", "fork", "switch_session" }) |name|
        try std.testing.expect(!(try Case.truth(try byCommand(responses, name), "cancelled")));
    try std.testing.expectEqual(@as(i64, 0), try Case.number(state, "pendingMessageCount"));
    try std.testing.expectEqualStrings("started", try Case.text(try byCommand(responses, "prompt"), "disposition"));
    try std.testing.expectEqualStrings("hello", try Case.text(try byCommand(responses, "get_last_assistant_text"), "text"));
    try std.testing.expectEqual(@as(usize, 10), try Case.count(try byCommand(responses, "get_messages"), "messages"));
    const entries = try byCommand(responses, "get_entries");
    try std.testing.expectEqual(@as(usize, 9), try Case.count(entries, "entries"));
    try std.testing.expectEqualStrings(try Case.text(try byCommand(responses, "get_tree"), "leafId"), try Case.text(entries, "leafId"));
    try std.testing.expectEqual(@as(i64, 10), try Case.number(try byCommand(responses, "get_session_stats"), "totalMessages"));
    try std.testing.expectEqual(@as(usize, 5), try Case.count(try byCommand(responses, "get_fork_messages"), "messages"));
    try std.testing.expectEqualStrings("two", try Case.text(try byCommand(responses, "fork"), "text"));
    try Case.contains(try Case.text(try byCommand(responses, "bash"), "output"), "rpc-fixture");
    try Case.absent(try ctx.read("rpc.html"), "rpc-fixture");
    try std.testing.expectEqualStrings(seed, try ctx.read("seed.jsonl"));
}
