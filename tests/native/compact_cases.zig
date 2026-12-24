//! Native executable checks of active-history, usage and compaction accounting.
const std = @import("std");
const Case = @import("case.zig");

pub const cases = .{
    .{ "test_whole_file_stats_exclude_native_compaction_replays", noReplayRebilling },
    .{ "test_account_for_tool_result_usage_once_without_pricing_unknown_charges", resultUsage },
    .{ "test_manual_compaction_reports_message_estimate_without_envelopes_or_hidden_data", manualEstimate },
    .{ "test_auto_compaction_context_budget_uses_active_path_without_extra_calls", autoBudget },
    .{ "test_context_usage_observed_not_lifetime_and_invalid_budget_settings", liveUsage },
    .{ "test_compaction_never_inflates_usage_messages_or_fork_choices", accounting },
    .{ "test_custom_compaction_is_local_and_preserves_utf8_keywords", custom },
    .{ "test_local_manual_and_automatic_compaction_exclude_ignored_archive_system_rows", ignoredArchiveSystemCompaction },
    .{ "test_session_compact_preview_matches_the_local_cut_without_mutation", previewCut },
    .{ "test_explicit_bad_attachment_does_not_send_incomplete_prompt", badAttachment },
    .{ "test_rpc_summary_strategy_requires_host_and_never_dispatches_implicitly", summaryStrategyGate },
};

fn last(items: []const Case.Json) Case.Json {
    return items[items.len - 1];
}

fn appendJson(ctx: *Case, out: *std.Io.Writer, value: anytype) !void {
    try out.writeAll(try std.json.Stringify.valueAlloc(ctx.a, value, .{}));
    try out.writeByte('\n');
}

fn repeat(ctx: *Case, item: anytype, count: usize) !void {
    const rows = try ctx.a.alloc(@TypeOf(item), count);
    for (rows) |*entry| entry.* = item;
    try ctx.answersValue(rows);
}

fn noReplayRebilling(ctx: *Case) !void {
    try repeat(ctx, .{ .content = "answer", .usage = .{ .input = 7, .output = 3 } }, 5);
    _ = try ctx.pi(&.{ "--session", "test.jsonl", "-i" }, .{ .input = "hi\n" ** 5 ++ "/compact\n/quit\n" });
    const result = try ctx.parse((try ctx.pi(&.{ "--session-stats", "test.jsonl", "--mode", "json" }, .{ .mock = false })).stdout);
    try std.testing.expectEqualStrings("native", try Case.text(result, "format"));
    try std.testing.expectEqual(@as(i64, 7), try Case.number(result, "projectionEntries"));
    try std.testing.expectEqual(@as(i64, 50), try total(try Case.field(result, "totals")));
    try std.testing.expectEqual(@as(i64, 5), try Case.number(try Case.field(result, "byKind"), "assistant"));
}

fn total(row: Case.Json) !i64 {
    return Case.number(try Case.field(row, "tokens"), "total");
}

fn resultUsage(ctx: *Case) !void {
    try ctx.write("answers.json",
        \\[{"content":"","tool_calls":[{"name":"read","id":"r","arguments":{"path":"absent.txt"}}],"usage":{"input":10,"output":2}},
        \\{"content":"ok","usage":{"input":11,"output":3}}]
    );
    _ = try ctx.pi(&.{ "--session", "source.jsonl", "--tools", "read", "-p", "read" }, .{});
    _ = try ctx.pi(&.{ "--export-jsonl", "source.jsonl", "exchange.jsonl" }, .{ .mock = false });
    const exchanged = try ctx.jsonLines(try ctx.read("exchange.jsonl"));
    var edited = std.Io.Writer.Allocating.init(ctx.a);
    defer edited.deinit();
    var changed: usize = 0;
    for (exchanged) |item| {
        var row = item;
        if (row.object.get("message")) |before| {
            var message = before;
            if (message == .object and Case.eql(try Case.text(message, "role"), "toolResult")) {
                const recorded = try ctx.parse("{\"input\":5,\"output\":2,\"cacheRead\":3,\"totalTokens\":999}");
                try message.object.put(ctx.a, "usage", recorded);
                try row.object.put(ctx.a, "message", message);
                changed += 1;
            }
        }
        try appendJson(ctx, &edited.writer, row);
    }
    try std.testing.expectEqual(@as(usize, 1), changed);
    try ctx.write("priced.jsonl", edited.written());
    const resp = try ctx.rpc("{\"type\":\"get_session_stats\"}\n", &.{ "--no-session", "--session", "priced.jsonl" });
    try std.testing.expectEqual(@as(usize, 1), resp.len);
    const d = try Case.data(resp[0]);
    try std.testing.expectEqual(@as(i64, 36), try total(d));
    try std.testing.expectEqual(@as(i64, 1), try Case.number(d, "toolUsageRecords"));
    try std.testing.expectEqual(@as(i64, 2), try Case.number(d, "usageRecords"));
    try std.testing.expect(try Case.truth(d, "usageComplete"));
    try std.testing.expect((try Case.field(d, "cost")) == .null);
}

fn units(text: []const u8) !usize {
    var count: usize = 0;
    var it = (try std.unicode.Utf8View.init(text)).iterator();
    while (it.nextCodepoint()) |cp| count += if (cp > 0xffff) @as(usize, 2) else 1;
    return count;
}

fn projected(ctx: *Case, messages: []const Case.Json) !i64 {
    var sum: usize = 0;
    for (messages) |row| {
        var size: usize = 0;
        for ((try Case.field(row, "content")).array.items) |part| {
            const kind = try Case.text(part, "type");
            if (Case.eql(kind, "text")) {
                size += try units(try Case.text(part, "text"));
            } else if (Case.eql(kind, "toolCall")) {
                size += try units(try Case.text(part, "name"));
                size += try units(try std.json.Stringify.valueAlloc(ctx.a, try Case.field(part, "arguments"), .{}));
            } else return error.UnexpectedProjectedFixtureBlock;
        }
        sum += (size + 3) / 4;
    }
    return @intCast(sum);
}

fn firstOrOnly(items: []const Case.Json) !Case.Json {
    try std.testing.expectEqual(@as(usize, 1), items.len);
    return items[0];
}

fn response(ctx: *Case, rows: []const Case.Json, id: []const u8) !Case.Json {
    return firstOrOnly(try ctx.pick(try ctx.pick(rows, "type", "response"), "id", id));
}

fn tagged(ctx: *Case, rows: []const Case.Json, id: []const u8) !Case.Json {
    return Case.data(try response(ctx, rows, id));
}

fn manualEstimate(ctx: *Case) !void {
    const a = "irrelevant-id-0" ** 9;
    const b = "irrelevant-id-1" ** 9;
    var output = std.Io.Writer.Allocating.init(ctx.a);
    defer output.deinit();
    try appendJson(ctx, &output.writer, .{ .type = "header", .id = "tool-budget", .cwd = ctx.root });
    for (0..8) |i| {
        try appendJson(ctx, &output.writer, .{ .type = "message", .id = try std.fmt.allocPrint(ctx.a, "m{d}", .{i + 1}), .parentId = if (i > 0) try std.fmt.allocPrint(ctx.a, "m{d}", .{i}) else null, .role = "user", .content = "earlier 😀" });
    }
    try appendJson(ctx, &output.writer, .{ .type = "message", .id = "m9", .parentId = "m8", .role = "user", .content = "😀😀z" });
    const Call = struct { id: []const u8, type: []const u8 = "function", function: struct { name: []const u8, arguments: []const u8 } };
    try appendJson(ctx, &output.writer, .{
        .type = "message",
        .id = "m10",
        .parentId = "m9",
        .role = "assistant",
        .content = "⭐",
        .toolCalls = [_]Call{
            .{ .id = a, .function = .{ .name = "read", .arguments = "{\"x\":\"😀\"}" } },
            .{ .id = b, .function = .{ .name = "ls", .arguments = "{\"s\":\"\\n✓\"}" } },
        },
    });
    try appendJson(ctx, &output.writer, .{ .type = "message", .id = "m11", .parentId = "m10", .role = "tool", .content = "one", .toolCallId = a, .toolName = "read" });
    try appendJson(ctx, &output.writer, .{ .type = "message", .id = "m12", .parentId = "m11", .role = "tool", .content = "two", .toolCallId = b, .toolName = "ls" });
    try appendJson(ctx, &output.writer, .{ .type = "message", .id = "m13", .parentId = "m12", .role = "assistant", .content = "reply" });
    try appendJson(ctx, &output.writer, .{ .type = "message", .id = "m14", .parentId = "m13", .role = "custom", .content = "hidden-context", .customType = "notice", .display = false });
    try ctx.write("tool-budget.jsonl", output.written());

    const events = try ctx.rpc("{\"type\":\"compact\",\"id\":\"c\"}\n{\"type\":\"get_messages\",\"id\":\"m\"}\n", &.{ "--no-tools", "--session", "tool-budget.jsonl", "--no-session" });
    const usage = try tagged(ctx, events, "c");
    const messages = (try Case.field(try tagged(ctx, events, "m"), "messages")).array.items;
    try std.testing.expectEqual(@as(usize, 7), messages.len);
    try std.testing.expectEqual(try projected(ctx, messages), try Case.number(usage, "estimatedTokensAfter"));
    try Case.absent(try std.json.Stringify.valueAlloc(ctx.a, usage, .{}), "hidden-context");
    try std.testing.expectEqualStrings(output.written(), try ctx.read("tool-budget.jsonl"));
}

fn autoBudget(ctx: *Case) !void {
    try ctx.write("agent/settings.json", "{\"compaction\":{\"enabled\":true,\"contextWindow\":1800,\"reserveTokens\":128,\"keepRecentTokens\":30}}");
    try ctx.answers(&.{ "one", "two", "three" });
    const x = "{\"type\":\"prompt\",\"message\":\"" ++ ("x" ** 8500) ++ "\"}\n";
    const y = "{\"type\":\"prompt\",\"message\":\"" ++ ("y" ** 300) ++ "\"}\n";
    const z = "{\"type\":\"prompt\",\"message\":\"final\"}\n";
    const frames = try ctx.rpc(x ++ y ++ "{\"type\":\"get_context_usage\",\"id\":\"first\"}\n" ++ z ++
        "{\"type\":\"get_context_usage\",\"id\":\"latest\"}\n{\"type\":\"get_session_stats\",\"id\":\"totals\"}\n" ++
        "{\"type\":\"get_messages\",\"id\":\"active\"}\n", &.{ "--no-tools", "--session-id", "budget" });
    var compact: std.ArrayList(Case.Json) = .empty;
    for (frames) |row| if (std.mem.startsWith(u8, try Case.text(row, "type"), "compaction_")) {
        try compact.append(ctx.a, row);
    };
    try std.testing.expectEqual(@as(usize, 2), compact.items.len);
    for (compact.items, [_][]const u8{ "compaction_start", "compaction_end" }) |row, kind| {
        try std.testing.expectEqualStrings(kind, try Case.text(row, "type"));
        try std.testing.expectEqualStrings("threshold", try Case.text(row, "reason"));
    }
    const compact_result = try Case.field(compact.items[1], "result");
    try std.testing.expectEqual(@as(i64, 3), try Case.number(compact_result, "activeMessages"));
    const active = (try Case.field(try tagged(ctx, frames, "active"), "messages")).array.items;
    try std.testing.expectEqual(try projected(ctx, active[0..3]), try Case.number(compact_result, "estimatedTokensAfter"));
    try std.testing.expect(!(try Case.truth(compact.items[1], "willRetry")));
    const first = try tagged(ctx, frames, "first");
    const latest = try tagged(ctx, frames, "latest");
    const totals = try tagged(ctx, frames, "totals");
    try std.testing.expectEqual(@as(i64, 1672), try Case.number(first, "threshold"));
    try std.testing.expectEqual(@as(i64, 30), try Case.number(first, "keepRecentTokens"));
    try std.testing.expect((try Case.number(first, "tokens")) > 1800);
    try std.testing.expect((try Case.number(latest, "tokens")) < 400);
    try std.testing.expect((latest.object.get("lastUsageTokens") orelse .null) == .null);
    try std.testing.expectEqualStrings("text_estimate", try Case.text(latest, "method"));
    try std.testing.expectEqual(@as(i64, 3), try Case.number(totals, "assistantMessages"));
    try std.testing.expect(try Case.truth(latest, "awaitingFreshUsage"));
    try ctx.expectJson("{\"tokens\":null,\"contextWindow\":1800,\"percent\":null}", try Case.field(totals, "contextUsage"));
    try std.testing.expectEqual(@as(i64, 6), try Case.number(totals, "totalMessages"));
    try std.testing.expectEqual(@as(i64, 5), try Case.number(latest, "activeMessages"));
    try Case.contains(try std.json.Stringify.valueAlloc(ctx.a, active[0], .{}), "Compacted conversation");
    try Case.contains(try std.json.Stringify.valueAlloc(ctx.a, last(active), .{}), "three");
    const text = (try ctx.pi(&.{ "--session-id", "budget", "--interactive" }, .{ .input = "/context\n/quit\n" })).stdout;
    try Case.contains(text, "Context estimate:");
    try Case.contains(text, "window=1800");
    try Case.absent(text, "xxxx");
    try Case.absent(text, "yyyy");
    const second = try ctx.rpc(x ++ y ++ z ++ "{\"type\":\"get_context_usage\"}\n", &.{
        "--no-tools", "--no-session", "--context-window", "2048", "--no-auto-compact",
    });
    const context = try Case.data(last(second));
    try std.testing.expectEqual(@as(i64, 6), try Case.number(context, "activeMessages"));
    try std.testing.expectEqual(@as(i64, 2048), try Case.number(context, "contextWindow"));
}

fn liveUsage(ctx: *Case) !void {
    try ctx.write("answers.json", "[{\"content\":\"ok\",\"usage\":{\"input\":3,\"output\":4}},{\"content\":\"ok\",\"usage\":{\"input\":30,\"output\":8,\"cacheRead\":9}}]");
    const result = try ctx.rpc(
        \\{"type":"prompt","message":"a"}
        \\{"type":"prompt","message":"b"}
        \\{"type":"get_context_usage"}
        \\{"type":"get_session_stats"}
        \\
    , &.{ "--no-session", "--auto-compact", "--context-window", "4000" });
    const observed = try Case.data(result[result.len - 2]);
    try std.testing.expectEqual(@as(i64, 47), try Case.number(observed, "tokens"));
    try std.testing.expectEqualStrings("usage_plus_tail", try Case.text(observed, "method"));
    try std.testing.expectEqual(@as(i64, 47), try Case.number(observed, "lastUsageTokens"));
    try std.testing.expectEqual(@as(i64, 3000), try Case.number(observed, "threshold"));
    const stats = try Case.data(last(result));
    try std.testing.expectEqual(@as(i64, 54), try total(stats));
    try ctx.expectJson("{\"tokens\":47,\"contextWindow\":4000,\"percent\":1.175}", try Case.field(stats, "contextUsage"));
    for ([_][]const u8{ "0", "-1", "1000000001", "abc" }) |value|
        _ = try ctx.pi(&.{ "--context-window", value, "-p", "no" }, .{ .success = false });
    for ([_][]const u8{ "\"reserveTokens\":-1", "\"keepRecentTokens\":0", "\"contextWindow\":\"small\"" }) |bad| {
        try ctx.write("agent/settings.json", try std.fmt.allocPrint(ctx.a, "{{\"compaction\":{{{s}}}}}", .{bad}));
        _ = try ctx.pi(&.{ "-p", "no" }, .{ .success = false });
    }
}

fn num(value: Case.Json) !f64 {
    return switch (value) {
        .integer => @floatFromInt(value.integer),
        .float => value.float,
        else => error.ExpectedNumericFixture,
    };
}

fn accounting(ctx: *Case) !void {
    try repeat(ctx, .{ .content = "ok", .usage = .{
        .input = 3,
        .output = 4,
        .cost = .{ .input = 0.05, .output = 0.05, .cacheRead = 0, .cacheWrite = 0, .total = 0.1, .totalFromProvider = true },
    } }, 6);
    var input = std.Io.Writer.Allocating.init(ctx.a);
    defer input.deinit();
    for (0..6) |i| try input.writer.print("{{\"type\":\"prompt\",\"message\":\"original-{d}\"}}\n", .{i});
    try input.writer.writeAll("{\"type\":\"get_session_stats\",\"id\":\"before\"}\n{\"type\":\"compact\",\"id\":\"c\"}\n{\"type\":\"get_session_stats\",\"id\":\"after\"}\n");
    const replies = try ctx.rpc(input.written(), &.{ "--session-id", "digest" });
    try std.testing.expect(try Case.truth(try response(ctx, replies, "c"), "success"));
    const start = try firstOrOnly(try ctx.pick(replies, "type", "compaction_start"));
    const end = try firstOrOnly(try ctx.pick(replies, "type", "compaction_end"));
    try std.testing.expectEqualStrings("manual", try Case.text(start, "reason"));
    const compacted = try tagged(ctx, replies, "c");
    try std.testing.expect(Case.jsonEqual(try Case.field(end, "result"), compacted));
    try std.testing.expect(!(try Case.truth(end, "aborted")));
    try std.testing.expectEqual(@as(i64, 7), try Case.number(compacted, "tokensBefore"));
    try std.testing.expect(try Case.truth(compacted, "tokensBeforeEstimated"));

    const after = try ctx.rpc("{\"type\":\"get_session_stats\"}\n{\"type\":\"get_fork_messages\"}\n{\"type\":\"get_messages\"}\n", &.{ "--session-id", "digest" });
    try std.testing.expectEqual(@as(usize, 3), after.len);
    const state = try Case.data(after[0]);
    for ([_]Case.Json{ try tagged(ctx, replies, "before"), try tagged(ctx, replies, "after"), state }) |stats| {
        try std.testing.expectEqual(@as(i64, 12), try Case.number(stats, "totalMessages"));
        try std.testing.expectEqual(@as(i64, 6), try Case.number(stats, "assistantMessages"));
        try std.testing.expectEqual(@as(i64, 6), try Case.number(stats, "userMessages"));
        try std.testing.expectEqual(@as(i64, 42), try total(stats));
        try std.testing.expect(try Case.truth(stats, "usageComplete"));
        try std.testing.expectEqual(@as(i64, 6), try Case.number(stats, "providerBilledRecords"));
        try std.testing.expectApproxEqAbs(@as(f64, 0.6), try num(try Case.field(stats, "cost")), 1e-7);
    }
    try std.testing.expectEqual(@as(i64, 7), try Case.number(state, "activeContextEntries"));
    const messages = (try Case.field(try Case.data(after[2]), "messages")).array.items;
    try std.testing.expectEqual(@as(usize, 7), messages.len);
    try std.testing.expectEqual(@as(usize, 6), try Case.count(try Case.data(after[1]), "messages"));
    try std.testing.expectEqual(@as(i64, 7), try Case.number(state, "projectionEntries"));
    try std.testing.expectEqual(try projected(ctx, messages), try Case.number(compacted, "estimatedTokensAfter"));
}

fn custom(ctx: *Case) !void {
    try repeat(ctx, .{ .content = "ok" }, 5);
    const first = "{\"type\":\"prompt\",\"message\":\"" ++ ("abc" ** 130) ++ "rocket-path ★\"}\n";
    const result = try ctx.rpc(first ++ ("{\"type\":\"prompt\",\"message\":\"more\"}\n" ** 4) ++
        "{\"type\":\"compact\",\"id\":\"invalid\",\"customInstructions\":true}\n{\"type\":\"compact\",\"id\":\"ok\",\"customInstructions\":\"ROCKET-PATH\"}\n", &.{"--no-session"});
    try std.testing.expectEqualStrings("ExpectedString", try Case.text(try response(ctx, result, "invalid"), "error"));
    const good = try tagged(ctx, result, "ok");
    try Case.contains(try Case.text(good, "summary"), "rocket-path ★");
    try std.testing.expectEqualStrings("local-keyword-extractive", try Case.text(good, "strategy"));
}

fn ignoredArchiveSystemCompaction(ctx: *Case) !void {
    const legacy = "[Compacted conversation summary]\nlegitimate legacy summary";
    const ignored = "orbital fictional inert-system-record";
    const manual_source = "ignored-system-manual.jsonl";
    const manual =
        \\{"type":"header","id":"ignored-manual","cwd":".","tipId":"a10"}
        \\{"type":"message","id":"a1","role":"user","content":"orbital visible conversation"}
        \\{"type":"message","id":"a2","parentId":"a1","role":"system","content":"orbital fictional inert-system-record"}
        \\{"type":"message","id":"a3","parentId":"a2","role":"system","content":"[Compacted conversation summary]\nlegitimate legacy summary"}
        \\{"type":"message","id":"a4","parentId":"a3","role":"system","content":"orbital second ignored system record"}
        \\{"type":"message","id":"a5","parentId":"a4","role":"user","content":"recent question"}
        \\{"type":"message","id":"a6","parentId":"a5","role":"assistant","content":"recent answer"}
        \\{"type":"message","id":"a7","parentId":"a6","role":"user","content":"next question"}
        \\{"type":"message","id":"a8","parentId":"a7","role":"assistant","content":"next answer"}
        \\{"type":"message","id":"a9","parentId":"a8","role":"user","content":"last question"}
        \\{"type":"message","id":"a10","parentId":"a9","role":"assistant","content":"last answer"}
        \\
    ;
    try ctx.answers(&.{});
    try ctx.write(manual_source, manual);
    const preview_frames = try ctx.rpc("{\"type\":\"get_compaction_preview\",\"id\":\"preview\",\"customInstructions\":\"orbital\"}\n", &.{ "--session", manual_source });
    const plan = try tagged(ctx, preview_frames, "preview");
    try std.testing.expectEqual(@as(i64, 4), try Case.number(plan, "replaced"));
    try std.testing.expectEqual(@as(i64, 6), try Case.number(plan, "retained"));
    try std.testing.expectEqualStrings(manual, try ctx.read(manual_source));

    const manual_frames = try ctx.rpc("{\"type\":\"compact\",\"id\":\"apply\",\"customInstructions\":\"orbital\"}\n", &.{ "--session", manual_source });
    const result = try tagged(ctx, manual_frames, "apply");
    const summary = try Case.text(result, "summary");
    try std.testing.expectEqual(@as(i64, @intCast(summary.len)), try Case.number(plan, "summaryBytes"));
    try Case.contains(summary, "orbital visible conversation");
    try Case.contains(summary, "legitimate legacy summary");
    try Case.absent(summary, "inert-system-record");
    try Case.absent(summary, "second ignored system record");
    const manual_rows = try ctx.jsonLines(try ctx.read(manual_source));
    try std.testing.expectEqualStrings(summary, try Case.text(try firstOrOnly(try ctx.pick(manual_rows, "piZigEntryKind", "summary")), "content"));
    try std.testing.expectEqual(@as(usize, 6), (try ctx.pick(manual_rows, "piZigEntryKind", "replay")).len);
    try std.testing.expectEqualStrings(ignored, try Case.text(try firstOrOnly(try ctx.pick(manual_rows, "id", "a2")), "content"));
    try std.testing.expectEqualStrings(legacy, try Case.text(try firstOrOnly(try ctx.pick(manual_rows, "id", "a3")), "content"));

    const ignored_source = "ignored-system-only.jsonl";
    const ignored_only =
        \\{"type":"header","id":"ignored-only","cwd":".","tipId":"o8"}
        \\{"type":"message","id":"o1","role":"system","content":"orbital ignored archive one"}
        \\{"type":"message","id":"o2","parentId":"o1","role":"system","content":"orbital ignored archive two"}
        \\{"type":"message","id":"o3","parentId":"o2","role":"user","content":"recent user"}
        \\{"type":"message","id":"o4","parentId":"o3","role":"assistant","content":"recent assistant"}
        \\{"type":"message","id":"o5","parentId":"o4","role":"user","content":"next user"}
        \\{"type":"message","id":"o6","parentId":"o5","role":"assistant","content":"next assistant"}
        \\{"type":"message","id":"o7","parentId":"o6","role":"user","content":"last user"}
        \\{"type":"message","id":"o8","parentId":"o7","role":"assistant","content":"last assistant"}
        \\
    ;
    try ctx.write(ignored_source, ignored_only);
    const refused = try ctx.rpc(
        "{\"type\":\"get_compaction_preview\",\"id\":\"none\",\"customInstructions\":\"orbital\"}\n" ++
            "{\"type\":\"compact\",\"id\":\"refused\",\"customInstructions\":\"orbital\"}\n",
        &.{ "--session", ignored_source },
    );
    try std.testing.expect((try tagged(ctx, refused, "none")) == .null);
    try std.testing.expectEqualStrings("NoSafeCompactionBoundary", try Case.text(try response(ctx, refused, "refused"), "error"));
    try std.testing.expectEqualStrings(ignored_only, try ctx.read(ignored_source));

    const auto_source = "ignored-system-auto.jsonl";
    const prefix =
        \\{"type":"header","id":"ignored-auto","cwd":".","tipId":"h4"}
        \\{"type":"message","id":"h1","role":"user","content":"initial ordinary conversation"}
        \\{"type":"message","id":"h2","parentId":"h1","role":"system","content":"orbital fictional inert-system-record"}
        \\{"type":"message","id":"h3","parentId":"h2","role":"system","content":"[Compacted conversation summary]\nlegitimate legacy summary"}
        \\{"type":"message","id":"h4","parentId":"h3","role":"system","content":"orbital second ignored system record"}
        \\
    ;
    try ctx.write(auto_source, prefix);
    try ctx.write("agent/settings.json", "{\"compaction\":{\"enabled\":true,\"contextWindow\":1800,\"reserveTokens\":128,\"keepRecentTokens\":30}}");
    try ctx.answers(&.{ "one", "two", "three" });
    const x = "{\"type\":\"prompt\",\"message\":\"" ++ ("x" ** 8500) ++ "\"}\n";
    const y = "{\"type\":\"prompt\",\"message\":\"" ++ ("y" ** 300) ++ "\"}\n";
    const z = "{\"type\":\"prompt\",\"message\":\"final\"}\n";
    const automatic = try ctx.rpc(x ++ y ++ z ++ "{\"type\":\"get_session_stats\",\"id\":\"stats\"}\n", &.{ "--session", auto_source, "--no-tools" });
    const done = try firstOrOnly(try ctx.pick(automatic, "type", "compaction_end"));
    try std.testing.expectEqualStrings("threshold", try Case.text(done, "reason"));
    try std.testing.expect(!(try Case.truth(done, "willRetry")));
    try std.testing.expect(!(try Case.truth(done, "aborted")));
    const auto_summary = try Case.text(try Case.field(done, "result"), "summary");
    try Case.contains(auto_summary, "legitimate legacy summary");
    try Case.absent(auto_summary, "inert-system-record");
    try Case.absent(auto_summary, "second ignored system record");
    try std.testing.expectEqual(@as(i64, 3), try Case.number(try tagged(ctx, automatic, "stats"), "assistantMessages"));
    const auto_rows = try ctx.jsonLines(try ctx.read(auto_source));
    try std.testing.expectEqualStrings(auto_summary, try Case.text(try firstOrOnly(try ctx.pick(auto_rows, "piZigEntryKind", "summary")), "content"));
    try std.testing.expectEqualStrings(ignored, try Case.text(try firstOrOnly(try ctx.pick(auto_rows, "id", "h2")), "content"));
    try std.testing.expectEqualStrings(legacy, try Case.text(try firstOrOnly(try ctx.pick(auto_rows, "id", "h3")), "content"));
}

fn previewCut(ctx: *Case) !void {
    const source = "compact-plan.jsonl";
    const archive =
        \\{ "type":"header", "id":"compact-plan", "cwd":".", "tipId":"a12" }
        \\{"type":"message","id":"a1","role":"user","content":"ORBITAL visible fixture ★"}
        \\{"type":"message","id":"a2","parentId":"a1","role":"custom","display":false,"content":"ORBITAL HIDDEN-COMPACT-PLAN-FIXTURE"}
        \\{"type":"message","id":"a3","parentId":"a2","role":"assistant","content":"first answer"}
        \\{"type":"message","id":"a4","parentId":"a3","role":"user","content":"next question"}
        \\{"type":"message","id":"a5","parentId":"a4","role":"assistant","content":"","toolCalls":[{"id":"left","type":"function","function":{"name":"read","arguments":"{}"}},{"id":"right","type":"function","function":{"name":"read","arguments":"{}"}}]}
        \\{"type":"message","id":"a6","parentId":"a5","role":"tool","toolCallId":"left","toolName":"read","content":"first fixture result"}
        \\{"type":"message","id":"a7","parentId":"a6","role":"system","content":"inert legacy fixture"}
        \\{"type":"message","id":"a8","parentId":"a7","role":"tool","toolCallId":"right","toolName":"read","content":"second fixture result"}
        \\{"type":"message","id":"a9","parentId":"a8","role":"user","content":"more"}
        \\{"type":"message","id":"a10","parentId":"a9","role":"assistant","content":"another answer"}
        \\{"type":"message","id":"a11","parentId":"a10","role":"user","content":"last question"}
        \\{"type":"message","id":"a12","parentId":"a11","role":"assistant","content":"last answer"}
        \\{"type":"message","id":"side","parentId":"a1","role":"assistant","content":"ORBITAL SIBLING-COMPACT-PLAN-FIXTURE"}
        \\
    ;
    try ctx.write(source, archive);
    try ctx.answers(&.{});
    const result = try ctx.pi(&.{ "--session", source, "-i" }, .{
        .input = "/session compact-preview orbital\n/session\tcompact-preview orbital\n/session compact-preview " ++
            "x" ** 1025 ++ "\n/quit\n",
    });
    try Case.contains(result.stdout, "Usage: /session compact-preview [focus terms]");
    try Case.contains(result.stdout, "Invalid compaction focus. Nothing changed.");
    try Case.absent(result.stdout, "ORBITAL visible fixture");
    try Case.absent(result.stdout, "HIDDEN-COMPACT-PLAN-FIXTURE");
    try Case.absent(result.stdout, "SIBLING-COMPACT-PLAN-FIXTURE");
    try std.testing.expectEqualStrings(archive, try ctx.read(source));

    const short = try ctx.pi(&.{ "--session", source, "--session-leaf", "side", "--no-session", "-i" }, .{
        .input = "/session compact-preview orbital\n/quit\n",
    });
    try Case.contains(short.stdout, "Compaction preview: no safe change needed. Nothing changed.");
    try std.testing.expectEqualStrings(archive, try ctx.read(source));

    const applied = try ctx.pi(&.{ "--session", source, "-i" }, .{ .input = "/compact orbital\n/quit\n" });
    try Case.contains(applied.stdout, "Session compacted with local keyword focus.");
    const rows = try ctx.jsonLines(try ctx.read(source));
    const summary = try Case.text(try firstOrOnly(try ctx.pick(rows, "piZigEntryKind", "summary")), "content");
    try Case.contains(summary, "ORBITAL visible fixture ★");
    try Case.absent(summary, "HIDDEN-COMPACT-PLAN-FIXTURE");
    try Case.absent(summary, "SIBLING-COMPACT-PLAN-FIXTURE");
    try Case.contains(result.stdout, try std.fmt.allocPrint(
        ctx.a,
        "Compaction preview: would replace 4 older active-path entries with a {d}-byte local summary and keep 8 recent entries. Nothing changed.",
        .{summary.len},
    ));
    try std.testing.expectEqual(@as(usize, 8), (try ctx.pick(rows, "piZigEntryKind", "replay")).len);
}

fn badAttachment(ctx: *Case) !void {
    _ = try ctx.pi(&.{ "--session", "missing.jsonl", "-p", "hello", "@missing.txt" }, .{ .success = false });
    try ctx.write("binary", "\x00test");
    _ = try ctx.pi(&.{ "--session", "missing.jsonl", "-p", "hello", "@binary" }, .{ .success = false });
    try std.testing.expect(!(try ctx.exists("missing.jsonl")));
}

fn summaryStrategyGate(ctx: *Case) !void {
    const source = "summary-gate-fictional.jsonl";
    var raw: std.Io.Writer.Allocating = .init(ctx.a);
    defer raw.deinit();
    try appendJson(ctx, &raw.writer, .{ .type = "header", .id = "fictional-summary-gate", .cwd = ctx.root });
    for (0..10) |i| {
        try appendJson(ctx, &raw.writer, .{
            .type = "message",
            .id = try std.fmt.allocPrint(ctx.a, "m{d}", .{i + 1}),
            .parentId = if (i == 0) null else try std.fmt.allocPrint(ctx.a, "m{d}", .{i}),
            .role = "user",
            .content = "fictional saved history",
        });
    }
    try ctx.write(source, raw.written());
    try ctx.answers(&.{});
    const refused = try ctx.rpc(
        \\{"type":"get_compaction_preview","id":"preview","summaryStrategy":"provider"}
        \\{"type":"compact","id":"provider","summaryStrategy":"provider","customInstructions":"fictional instructions"}
        \\{"type":"compact","id":"invalid","summaryStrategy":true}
        \\{"type":"get_messages","id":"unchanged"}
        \\
    , &.{ "--session", source });
    try std.testing.expectEqualStrings("GeneratedSummaryPreviewUnsupported", try Case.text(try response(ctx, refused, "preview"), "error"));
    try std.testing.expectEqualStrings("SummaryProviderUnavailable", try Case.text(try response(ctx, refused, "provider"), "error"));
    try std.testing.expectEqualStrings("InvalidSummaryStrategy", try Case.text(try response(ctx, refused, "invalid"), "error"));
    try std.testing.expectEqual(@as(usize, 0), (try ctx.pick(refused, "type", "compaction_start")).len);
    try std.testing.expectEqual(@as(usize, 0), (try ctx.pick(refused, "type", "compaction_end")).len);
    try std.testing.expectEqual(@as(usize, 10), (try Case.field(try tagged(ctx, refused, "unchanged"), "messages")).array.items.len);
    try std.testing.expectEqualStrings(raw.written(), try ctx.read(source));
    const local = try ctx.rpc("{\"type\":\"compact\",\"id\":\"local\",\"summaryStrategy\":\"local\"}\n", &.{ "--session", source, "--no-session" });
    try std.testing.expectEqualStrings("local-extractive", try Case.text(try tagged(ctx, local, "local"), "strategy"));
    try std.testing.expectEqual(@as(usize, 1), (try ctx.pick(local, "type", "compaction_start")).len);
    try std.testing.expectEqual(@as(usize, 1), (try ctx.pick(local, "type", "compaction_end")).len);
    try std.testing.expectEqualStrings(raw.written(), try ctx.read(source));
}
