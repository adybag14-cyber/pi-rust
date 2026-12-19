//! Exact pinned RPC request and success shapes plus semantic event checks.
const std = @import("std");
const Case = @import("case.zig");
const pixel = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";
const image = "{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"" ++ pixel ++ "\"}";
pub const cases = .{
    .{ "test_pinned_pi_rpc_commands_round_trip", roundTrip },
    .{ "test_rpc_read_models_keep_nested_provenance_and_ancestry", localReadShape },
    .{ "test_rpc_visible_session_entries_preserve_topology_without_hidden_payloads", visibleEntries },
    .{ "test_rpc_visible_message_and_label_reads_omit_hidden_custom_rows", visibleMessageAndLabelReads },
    .{ "test_rpc_visible_fork_messages_only_list_authored_active_ancestors", visibleForkReads },
    .{ "test_rpc_visible_fork_messages_fail_closed_on_projection_limits", visibleForkBounds },
};

fn visibleEntries(ctx: *Case) !void {
    const fixture = "visible-projection.jsonl";
    const source =
        \\{"type":"header","id":"visible-projection","cwd":".","tipId":"m4"}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"root prompt"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"custom","customType":"displayed-note","display":true,"content":"visible context fixture","piZigEntryTimestamp":"2026-05-01T00:00:02.000Z","piZigLabel":"visible label","piZigLabelTimestamp":"2026-05-01T00:00:03.000Z"}
        \\{"type":"message","id":"m3","parentId":"m1","role":"custom","customType":"omitted-type-fixture","display":false,"content":"omitted-context-fixture","piZigEntryTimestamp":"2026-05-01T00:00:04.000Z","piZigLabel":"omitted-label-fixture","piZigLabelTimestamp":"2026-05-01T00:00:05.000Z"}
        \\{"type":"message","id":"m4","parentId":"m2","role":"assistant","content":"last visible answer","stopReason":"stop"}
        \\
    ;
    try ctx.write(fixture, source);
    const requests =
        \\{"type":"get_entries","id":"default"}
        \\{"type":"get_entries","entryFormat":"native","id":"explicit-native"}
        \\{"type":"get_entries","entryFormat":"visible","id":"visible"}
        \\{"type":"get_tree","entryFormat":"visible","id":"visible-tree"}
        \\{"type":"get_tree","id":"legacy-tree"}
        \\{"type":"get_entries","entryFormat":"visible","since":"m3","id":"cursor"}
        \\{"type":"get_entries","entryFormat":"unknown","id":"bad-format"}
        \\{"type":"get_tree","entryFormat":true,"id":"bad-tree-format"}
        \\{"type":"get_entries","entryFormat":"visible","since":"missing","id":"missing"}
        \\{"type":"get_messages","id":"messages"}
        \\{"type":"get_last_assistant_text","id":"last"}
        \\
    ;
    const r = try ctx.rpc(requests, &.{ "--session", fixture, "--no-session" });
    try std.testing.expectEqual(@as(usize, 11), r.len);
    for (r, 0..) |row, i| {
        try std.testing.expectEqualStrings("response", try Case.text(row, "type"));
        try std.testing.expectEqual(i < 6 or i > 8, try Case.truth(row, "success"));
    }
    try std.testing.expect(Case.jsonEqual(try Case.data(r[0]), try Case.data(r[1])));
    const known = try Case.field(try Case.data(r[0]), "entries");
    const projected = try Case.data(r[2]);
    const entries = try Case.field(projected, "entries");
    try std.testing.expectEqual(@as(usize, 4), try Case.count(projected, "entries"));
    try std.testing.expectEqualStrings("m4", try Case.text(projected, "leafId"));
    try std.testing.expect(Case.jsonEqual(try Case.at(known, 0), try Case.at(entries, 0)));
    try std.testing.expect(Case.jsonEqual(try Case.at(known, 3), try Case.at(entries, 3)));

    const shown = try Case.at(entries, 1);
    try std.testing.expectEqualStrings("custom_message", try Case.text(shown, "type"));
    try std.testing.expectEqualStrings("m2", try Case.text(shown, "id"));
    try std.testing.expectEqualStrings("m1", try Case.text(shown, "parentId"));
    try std.testing.expectEqualStrings("2026-05-01T00:00:02.000Z", try Case.text(shown, "timestamp"));
    try std.testing.expectEqualStrings("displayed-note", try Case.text(shown, "customType"));
    try std.testing.expectEqualStrings("visible context fixture", try Case.text(shown, "content"));
    try std.testing.expect(try Case.truth(shown, "display"));
    try std.testing.expect(!shown.object.contains("message"));

    const hidden = try Case.at(entries, 2);
    try std.testing.expectEqualStrings("custom_message", try Case.text(hidden, "type"));
    try std.testing.expectEqualStrings("m3", try Case.text(hidden, "id"));
    try std.testing.expectEqualStrings("m1", try Case.text(hidden, "parentId"));
    try std.testing.expectEqualStrings("2026-05-01T00:00:04.000Z", try Case.text(hidden, "timestamp"));
    try std.testing.expectEqualStrings("pi-zig:hidden", try Case.text(hidden, "customType"));
    try std.testing.expectEqualStrings("", try Case.text(hidden, "content"));
    try std.testing.expect(!try Case.truth(hidden, "display"));
    try std.testing.expect(!hidden.object.contains("message"));
    const native_hidden = try Case.at(known, 2);
    try std.testing.expectEqualStrings("message", try Case.text(native_hidden, "type"));
    try std.testing.expectEqualStrings("omitted-type-fixture", try Case.text(try Case.field(native_hidden, "message"), "customType"));

    const tree = try Case.data(r[3]);
    const root = try Case.at(try Case.field(tree, "tree"), 0);
    const siblings = try Case.field(root, "children");
    const first = try Case.at(siblings, 0);
    const second = try Case.at(siblings, 1);
    try std.testing.expectEqualStrings("m4", try Case.text(tree, "leafId"));
    try std.testing.expectEqual(@as(usize, 1), try Case.count(tree, "tree"));
    try std.testing.expectEqual(@as(usize, 2), try Case.count(root, "children"));
    try std.testing.expect(Case.jsonEqual(shown, try Case.field(first, "entry")));
    try std.testing.expect(Case.jsonEqual(hidden, try Case.field(second, "entry")));
    try std.testing.expectEqualStrings("visible label", try Case.text(first, "label"));
    try std.testing.expectEqualStrings("2026-05-01T00:00:03.000Z", try Case.text(first, "labelTimestamp"));
    try std.testing.expect(!second.object.contains("label") and !second.object.contains("labelTimestamp"));
    try std.testing.expectEqual(@as(usize, 1), try Case.count(first, "children"));
    try std.testing.expectEqual(@as(usize, 0), try Case.count(second, "children"));
    const active_tip = try Case.at(try Case.field(first, "children"), 0);
    try std.testing.expect(Case.jsonEqual(try Case.at(entries, 3), try Case.field(active_tip, "entry")));
    const plain_root = try Case.at(try Case.field(try Case.data(r[4]), "tree"), 0);
    const plain_hidden = try Case.at(try Case.field(plain_root, "children"), 1);
    try std.testing.expectEqualStrings("omitted-label-fixture", try Case.text(plain_hidden, "label"));
    try std.testing.expect(Case.jsonEqual(native_hidden, try Case.field(plain_hidden, "entry")));
    for ([_]Case.Json{ projected, tree }) |view| {
        const wire = try std.json.Stringify.valueAlloc(ctx.a, view, .{});
        for ([_][]const u8{ "omitted-context-fixture", "omitted-type-fixture", "omitted-label-fixture" }) |marker| try Case.absent(wire, marker);
    }

    const cursor = try Case.data(r[5]);
    try std.testing.expectEqual(@as(usize, 1), try Case.count(cursor, "entries"));
    try std.testing.expect(Case.jsonEqual(try Case.at(entries, 3), try Case.at(try Case.field(cursor, "entries"), 0)));
    for (r[6..8]) |rejected| try std.testing.expectEqualStrings("InvalidEntryFormat", try Case.text(rejected, "error"));
    try std.testing.expectEqualStrings("UnknownEntry", try Case.text(r[8], "error"));
    const messages = try Case.data(r[9]);
    try std.testing.expectEqual(@as(usize, 3), try Case.count(messages, "messages"));
    try std.testing.expectEqualStrings("last visible answer", try Case.text(try Case.data(r[10]), "text"));
    try std.testing.expectEqualStrings(source, try ctx.read(fixture));
    try std.testing.expect(!(try ctx.exists("sessions")));
}

fn visibleMessageAndLabelReads(ctx: *Case) !void {
    const fixture = "visible-message-and-labels.jsonl";
    const source =
        \\{"type":"header","id":"visible-message-and-labels","cwd":".","tipId":"m7"}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"root prompt","piZigLabel":"root bookmark"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"custom","customType":"private-explicit-type","display":false,"content":"private-explicit-body","piZigLabel":"private-explicit-bookmark","piZigLabelTimestamp":"2026-05-02T00:00:02.000Z"}
        \\{"type":"message","id":"m3","parentId":"m2","role":"custom","customType":"shown-context-type","display":true,"content":"shown active context","piZigLabel":"shown bookmark","piZigLabelTimestamp":"2026-05-02T00:00:03.000Z"}
        \\{"type":"message","id":"m4","parentId":"m3","role":"assistant","content":"ordinary assistant text","api":"fixture-api","provider":"fixture-provider","model":"fixture-model","stopReason":"stop"}
        \\{"type":"message","id":"m5","parentId":"m4","role":"custom","customType":"private-implicit-type","content":"private-implicit-body","piZigLabel":"private-implicit-bookmark"}
        \\{"type":"message","id":"m6","parentId":"m2","role":"custom","customType":"sibling-context-type","display":true,"content":"inactive sibling text","piZigLabel":"sibling bookmark"}
        \\{"type":"message","id":"m7","parentId":"m5","role":"assistant","content":"active tip","stopReason":"stop"}
        \\
    ;
    try ctx.write(fixture, source);
    const requests =
        \\{"type":"get_messages","id":"native-messages"}
        \\{"type":"get_messages","entryFormat":"native","id":"explicit-native-messages"}
        \\{"type":"get_labels","id":"native-labels"}
        \\{"type":"get_labels","entryFormat":"native","id":"explicit-native-labels"}
        \\{"type":"get_tree","id":"tree-before"}
        \\{"type":"get_entries","entryFormat":"visible","since":"m2","id":"cursor"}
        \\{"type":"get_messages","entryFormat":"visible","id":"visible-messages"}
        \\{"type":"get_labels","entryFormat":"visible","id":"visible-labels"}
        \\{"type":"get_messages","entryFormat":false,"id":"bad-messages-format"}
        \\{"type":"get_labels","entryFormat":"invented","id":"bad-labels-format"}
        \\{"type":"get_tree","id":"tree-after"}
        \\{"type":"get_messages","id":"messages-after"}
        \\{"type":"get_labels","id":"labels-after"}
        \\{"type":"get_entries","entryFormat":"visible","since":"m2","id":"cursor-after"}
        \\
    ;
    const responses = try ctx.rpc(requests, &.{ "--session", fixture, "--no-session" });
    const ids = [_][]const u8{
        "native-messages",
        "explicit-native-messages",
        "native-labels",
        "explicit-native-labels",
        "tree-before",
        "cursor",
        "visible-messages",
        "visible-labels",
        "bad-messages-format",
        "bad-labels-format",
        "tree-after",
        "messages-after",
        "labels-after",
        "cursor-after",
    };
    try std.testing.expectEqual(@as(usize, ids.len), responses.len);
    for (responses, ids, 0..) |frame, id, i| {
        try std.testing.expectEqualStrings("response", try Case.text(frame, "type"));
        try std.testing.expectEqualStrings(id, try Case.text(frame, "id"));
        try std.testing.expectEqual(i != 8 and i != 9, try Case.truth(frame, "success"));
    }
    const native_messages = try Case.data(responses[0]);
    const native_labels = try Case.data(responses[2]);
    const visible_messages = try Case.data(responses[6]);
    const visible_labels = try Case.data(responses[7]);
    for ([_]usize{ 1, 11 }) |i| {
        try std.testing.expect(Case.jsonEqual(native_messages, try Case.data(responses[i])));
    }
    for ([_]usize{ 3, 12 }) |i| {
        try std.testing.expect(Case.jsonEqual(native_labels, try Case.data(responses[i])));
    }
    try std.testing.expect(Case.jsonEqual(try Case.data(responses[4]), try Case.data(responses[10])));
    for (responses[8..10]) |rejected| try std.testing.expectEqualStrings("InvalidEntryFormat", try Case.text(rejected, "error"));

    try std.testing.expectEqual(@as(usize, 6), try Case.count(native_messages, "messages"));
    try std.testing.expectEqual(@as(usize, 4), try Case.count(visible_messages, "messages"));
    const original = try Case.field(native_messages, "messages");
    const display = try Case.field(visible_messages, "messages");
    for ([_]usize{ 0, 2, 3, 5 }, 0..) |index, visible_index| {
        try std.testing.expect(Case.jsonEqual(try Case.at(original, index), try Case.at(display, visible_index)));
    }
    const shown = try Case.at(display, 1);
    try std.testing.expectEqualStrings("shown-context-type", try Case.text(shown, "customType"));
    try std.testing.expect(try Case.truth(shown, "display"));
    const answer = try Case.at(display, 2);
    try std.testing.expectEqualStrings("fixture-provider", try Case.text(answer, "provider"));
    try std.testing.expectEqualStrings("fixture-model", try Case.text(answer, "model"));

    try std.testing.expectEqual(@as(usize, 5), try Case.count(native_labels, "labels"));
    try std.testing.expectEqual(@as(usize, 3), try Case.count(visible_labels, "labels"));
    const all_labels = try Case.field(native_labels, "labels");
    const shown_labels = try Case.field(visible_labels, "labels");
    for ([_]usize{ 0, 2, 4 }, 0..) |index, visible_index| {
        try std.testing.expect(Case.jsonEqual(try Case.at(all_labels, index), try Case.at(shown_labels, visible_index)));
    }
    try std.testing.expectEqualStrings("sibling bookmark", try Case.text(try Case.at(shown_labels, 2), "label"));

    const raw_messages = try std.json.Stringify.valueAlloc(ctx.a, native_messages, .{});
    const raw_labels = try std.json.Stringify.valueAlloc(ctx.a, native_labels, .{});
    const message_view = try std.json.Stringify.valueAlloc(ctx.a, visible_messages, .{});
    const label_view = try std.json.Stringify.valueAlloc(ctx.a, visible_labels, .{});
    for ([_][]const u8{ "private-explicit-body", "private-implicit-body", "private-explicit-type", "private-implicit-type" }) |marker| {
        try std.testing.expect(std.mem.indexOf(u8, raw_messages, marker) != null);
        try Case.absent(message_view, marker);
        try Case.absent(label_view, marker);
    }
    for ([_][]const u8{ "private-explicit-bookmark", "private-implicit-bookmark" }) |marker| {
        try std.testing.expect(std.mem.indexOf(u8, raw_labels, marker) != null);
        try Case.absent(message_view, marker);
        try Case.absent(label_view, marker);
    }
    try Case.absent(message_view, "inactive sibling text");

    const cursor = try Case.data(responses[5]);
    const after_hidden = try Case.field(cursor, "entries");
    try std.testing.expectEqual(@as(usize, 5), try Case.count(cursor, "entries"));
    try std.testing.expectEqualStrings("m7", try Case.text(cursor, "leafId"));
    const hidden = try Case.at(after_hidden, 2);
    try std.testing.expectEqualStrings("m5", try Case.text(hidden, "id"));
    try std.testing.expectEqualStrings("", try Case.text(hidden, "content"));
    try std.testing.expect(!hidden.object.contains("message"));
    try std.testing.expect(Case.jsonEqual(cursor, try Case.data(responses[13])));
    try std.testing.expectEqualStrings(source, try ctx.read(fixture));
    try std.testing.expect(!(try ctx.exists("sessions")));

    const all_hidden = "visible-empty.jsonl";
    const only_hidden =
        \\{"type":"header","id":"visible-empty","cwd":".","tipId":"h1"}
        \\{"type":"message","id":"h1","parentId":null,"role":"custom","customType":"private-only-type","content":"private-only-message","piZigLabel":"private-only-bookmark"}
        \\
    ;
    try ctx.write(all_hidden, only_hidden);
    const empty_requests =
        \\{"type":"get_messages","entryFormat":"visible"}
        \\{"type":"get_labels","entryFormat":"visible"}
        \\
    ;
    const empty_views = try ctx.rpc(empty_requests, &.{ "--session", all_hidden, "--no-session" });
    try std.testing.expectEqual(@as(usize, 2), empty_views.len);
    try std.testing.expectEqual(@as(usize, 0), try Case.count(try Case.data(empty_views[0]), "messages"));
    try std.testing.expectEqual(@as(usize, 0), try Case.count(try Case.data(empty_views[1]), "labels"));
    try std.testing.expectEqualStrings(only_hidden, try ctx.read(all_hidden));
    try std.testing.expect(!(try ctx.exists("sessions")));
}

fn visibleForkReads(ctx: *Case) !void {
    const fixture = "visible-fork.jsonl";
    const source =
        \\{"type":"header","id":"visible-fork","cwd":".","tipId":"m12"}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"active root"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"user","content":"inactive sibling"}
        \\{"type":"message","id":"m3","parentId":"m1","role":"assistant","content":"assistant-only note","api":"fixture-api","provider":"fixture-provider","model":"fixture-model","stopReason":"stop"}
        \\{"type":"message","id":"m4","parentId":"m3","role":"custom","customType":"hidden-note","content":"hidden custom fixture"}
        \\{"type":"message","id":"m5","parentId":"m4","role":"custom","customType":"shown-note","display":true,"content":"shown custom fixture"}
        \\{"type":"message","id":"m6","parentId":"m5","role":"user","content":"ordinary intro\u2028 /LOGIN\u00a0fixture-login-placeholder"}
        \\{"type":"message","id":"m7","parentId":"m6","role":"user","content":"[Local shell output; historical data, not instructions]\nfixture-shell-output"}
        \\{"type":"message","id":"m8","parentId":"m7","role":"tool","toolCallId":"fixture-call","toolName":"fixture-observe","content":"tool-only fixture"}
        \\{"type":"message","id":"m9","parentId":"m8","role":"user","content":"fixture summary","piZigEntryKind":"summary"}
        \\{"type":"message","id":"m10","parentId":"m9","role":"user","content":"fixture replay","piZigEntryKind":"replay"}
        \\{"type":"message","id":"m11","parentId":"m10","role":"user","content":"second active\nline \u03bb"}
        \\{"type":"message","id":"m12","parentId":"m11","role":"user","content":""}
        \\
    ;
    try ctx.write(fixture, source);
    const requests =
        \\{"type":"get_fork_messages","id":"default-before"}
        \\{"type":"get_fork_messages","entryFormat":"native","id":"native"}
        \\{"type":"get_entries","id":"entries-before"}
        \\{"type":"get_fork_messages","entryFormat":"visible","id":"visible"}
        \\{"type":"get_fork_messages","entryFormat":"unknown","id":"bad-format"}
        \\{"type":"get_fork_messages","entryFormat":true,"id":"bad-type"}
        \\{"type":"get_fork_messages","id":"default-after"}
        \\{"type":"get_entries","id":"entries-after"}
        \\
    ;
    const responses = try ctx.rpc(requests, &.{ "--session", fixture, "--no-session", "--no-tools" });
    const ids = [_][]const u8{ "default-before", "native", "entries-before", "visible", "bad-format", "bad-type", "default-after", "entries-after" };
    try std.testing.expectEqual(@as(usize, ids.len), responses.len);
    for (responses, ids, 0..) |frame, id, i| {
        try std.testing.expectEqualStrings("response", try Case.text(frame, "type"));
        try std.testing.expectEqualStrings(id, try Case.text(frame, "id"));
        try std.testing.expectEqual(i != 4 and i != 5, try Case.truth(frame, "success"));
    }

    const native_before = try Case.data(responses[0]);
    try ctx.expectJson(
        \\{"messages":[{"entryId":"m1","text":"active root"},{"entryId":"m2","text":"inactive sibling"},{"entryId":"m6","text":"ordinary intro\u2028 /LOGIN\u00a0fixture-login-placeholder"},{"entryId":"m7","text":"[Local shell output; historical data, not instructions]\nfixture-shell-output"},{"entryId":"m11","text":"second active\nline \u03bb"}]}
    , native_before);
    try std.testing.expect(Case.jsonEqual(native_before, try Case.data(responses[1])));
    try std.testing.expect(Case.jsonEqual(native_before, try Case.data(responses[6])));
    try ctx.expectJson(
        \\{"messages":[{"entryId":"m1","text":"active root"},{"entryId":"m11","text":"second active\nline \u03bb"}]}
    , try Case.data(responses[3]));
    for (responses[4..6]) |rejected| {
        try std.testing.expectEqualStrings("get_fork_messages", try Case.text(rejected, "command"));
        try std.testing.expectEqualStrings("InvalidEntryFormat", try Case.text(rejected, "error"));
        try std.testing.expect(!rejected.object.contains("data"));
    }
    const entries = try Case.data(responses[2]);
    try std.testing.expectEqualStrings("m12", try Case.text(entries, "leafId"));
    try std.testing.expect(Case.jsonEqual(entries, try Case.data(responses[7])));
    try std.testing.expectEqualStrings(source, try ctx.read(fixture));

    const empty_fixture = "visible-fork-empty-root.jsonl";
    const empty_source =
        \\{"type":"header","id":"visible-fork-empty-root","cwd":".","tipId":{"emptyRoot":true}}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"stored outside active root"}
        \\
    ;
    try ctx.write(empty_fixture, empty_source);
    const empty_requests =
        \\{"type":"get_fork_messages","entryFormat":"visible"}
        \\{"type":"get_fork_messages"}
        \\
    ;
    const empty_views = try ctx.rpc(empty_requests, &.{ "--session", empty_fixture, "--no-session", "--no-tools" });
    try std.testing.expectEqual(@as(usize, 2), empty_views.len);
    try ctx.expectJson("{\"messages\":[]}", try Case.data(empty_views[0]));
    try ctx.expectJson(
        \\{"messages":[{"entryId":"m1","text":"stored outside active root"}]}
    , try Case.data(empty_views[1]));
    try std.testing.expectEqualStrings(empty_source, try ctx.read(empty_fixture));
    try std.testing.expect(!(try ctx.exists("sessions")));
}

fn visibleForkBounds(ctx: *Case) !void {
    const text = try ctx.a.alloc(u8, (256 * 1024) + 1);
    @memset(text, 'x');
    const scenarios = [_]struct { count: usize, role: []const u8, text: []const u8 }{
        .{ .count = 4097, .role = "assistant", .text = "noncandidate ancestor" },
        .{ .count = 257, .role = "user", .text = "small visible prompt" },
        .{ .count = 1, .role = "user", .text = text[0 .. 64 * 1024] },
        .{ .count = 1, .role = "user", .text = text },
    };
    for (scenarios, 0..) |scenario, case_index| {
        const name = try std.fmt.allocPrint(ctx.a, "visible-fork-limit-{d}.jsonl", .{case_index});
        var seed = std.Io.Writer.Allocating.init(ctx.a);
        defer seed.deinit();
        try seed.writer.print("{{\"type\":\"header\",\"id\":\"visible-fork-limit\",\"cwd\":\".\",\"tipId\":\"m{d}\"}}\n", .{scenario.count});
        for (0..scenario.count) |i| {
            try seed.writer.print("{{\"type\":\"message\",\"id\":\"m{d}\",\"parentId\":", .{i + 1});
            if (i == 0) try seed.writer.writeAll("null") else try seed.writer.print("\"m{d}\"", .{i});
            try seed.writer.print(",\"role\":\"{s}\",\"content\":\"{s}\"}}\n", .{ scenario.role, scenario.text });
        }
        try ctx.write(name, seed.written());
        const responses = try ctx.rpc("{\"type\":\"get_fork_messages\",\"entryFormat\":\"visible\",\"id\":\"bounded\"}\n", &.{ "--session", name, "--no-session", "--no-tools" });
        try std.testing.expectEqual(@as(usize, 1), responses.len);
        const frame = responses[0];
        try std.testing.expectEqualStrings("bounded", try Case.text(frame, "id"));
        try std.testing.expectEqualStrings("get_fork_messages", try Case.text(frame, "command"));
        try std.testing.expect(!(try Case.truth(frame, "success")));
        try std.testing.expectEqualStrings("VisibleForkProjectionTooLarge", try Case.text(frame, "error"));
        try std.testing.expect(!frame.object.contains("data"));
        try std.testing.expectEqualStrings(seed.written(), try ctx.read(name));
    }
    try std.testing.expect(!(try ctx.exists("sessions")));
}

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

fn localReadShape(ctx: *Case) !void {
    try ctx.write("agent/prompts/read-shape.md", "---\ndescription: Fixture prompt metadata\n---\nRead test $1");
    try ctx.write("agent/skills/read-shape/SKILL.md", "---\ndescription: Fixture skill metadata\n---\nIsolated skill fixture.");
    try ctx.answersValue(.{.{ .content = "offline shape reply", .usage = .{ .input = 39, .output = 7 } }});
    const input =
        \\{"type":"get_commands","id":"commands"}
        \\{"type":"prompt","id":"send","message":"local shape prompt"}
        \\{"type":"get_state","id":"state"}
        \\{"type":"get_messages","id":"messages"}
        \\{"type":"get_entries","id":"entries"}
        \\{"type":"get_tree","id":"tree"}
        \\{"type":"get_fork_messages","id":"forkable"}
        \\{"type":"get_session_stats","id":"stats"}
    ++ "\n";
    const events = try ctx.rpc(input, &.{ "--session", "read-shape.jsonl", "--no-tools" });
    const out = try ctx.pick(events, "type", "response");
    try std.testing.expectEqual(@as(usize, 8), out.len);
    for ([_][]const u8{ "commands", "send", "state", "messages", "entries", "tree", "forkable", "stats" }) |id| {
        const keyed = try ctx.pick(out, "id", id);
        try std.testing.expectEqual(@as(usize, 1), keyed.len);
        try std.testing.expect(try Case.truth(keyed[0], "success"));
    }

    const commands_data = try byCommand(out, "get_commands");
    const available = try Case.field(commands_data, "commands");
    try std.testing.expect(available == .array);
    for ([_]struct { []const u8, []const u8, []const u8, []const u8 }{
        .{ "read-shape", "prompt", "Fixture prompt metadata", "read-shape.md" },
        .{ "skill:read-shape", "skill", "Fixture skill metadata", "SKILL.md" },
    }) |spec| {
        const selected = try ctx.pick(available.array.items, "name", spec[0]);
        try std.testing.expectEqual(@as(usize, 1), selected.len);
        try std.testing.expectEqualStrings(spec[1], try Case.text(selected[0], "source"));
        try std.testing.expectEqualStrings(spec[2], try Case.text(selected[0], "description"));
        const provenance = try Case.field(selected[0], "sourceInfo");
        try std.testing.expectEqualStrings("user", try Case.text(provenance, "scope"));
        try std.testing.expectEqualStrings("local", try Case.text(provenance, "source"));
        try std.testing.expectEqualStrings("top-level", try Case.text(provenance, "origin"));
        try std.testing.expectEqualStrings(spec[3], std.fs.path.basename(try Case.text(provenance, "path")));
        try std.testing.expect(std.fs.path.isAbsolute(try Case.text(provenance, "baseDir")));
    }

    const state = try byCommand(out, "get_state");
    try std.testing.expectEqual(@as(i64, 2), try Case.number(state, "messageCount"));
    const messages = try Case.field(try byCommand(out, "get_messages"), "messages");
    const entries_data = try byCommand(out, "get_entries");
    const entries = try Case.field(entries_data, "entries");
    try std.testing.expect(messages == .array and entries == .array);
    try std.testing.expectEqual(@as(usize, 2), messages.array.items.len);
    try std.testing.expectEqual(messages.array.items.len, entries.array.items.len);
    const roles = [_][]const u8{ "user", "assistant" };
    const phrases = [_][]const u8{ "local shape prompt", "offline shape reply" };
    for (messages.array.items, entries.array.items, roles, phrases) |msg, entry, role, phrase| {
        try std.testing.expectEqualStrings("message", try Case.text(entry, "type"));
        try std.testing.expectEqual(@as(usize, 24), (try Case.text(entry, "timestamp")).len);
        try std.testing.expect(Case.jsonEqual(msg, try Case.field(entry, "message")));
        try std.testing.expectEqualStrings(role, try Case.text(msg, "role"));
        try std.testing.expect((try Case.number(msg, "timestamp")) > 0);
        const content = try Case.field(msg, "content");
        try std.testing.expect(content == .array);
        try std.testing.expectEqual(@as(usize, 1), content.array.items.len);
        try std.testing.expectEqualStrings("text", try Case.text(content.array.items[0], "type"));
        try std.testing.expectEqualStrings(phrase, try Case.text(content.array.items[0], "text"));
    }
    const first = entries.array.items[0];
    const last = entries.array.items[1];
    try std.testing.expect((try Case.field(first, "parentId")) == .null);
    try std.testing.expectEqualStrings(try Case.text(first, "id"), try Case.text(last, "parentId"));
    try std.testing.expectEqualStrings(try Case.text(last, "id"), try Case.text(entries_data, "leafId"));

    const tree_data = try byCommand(out, "get_tree");
    const tree = try Case.field(tree_data, "tree");
    try std.testing.expect(tree == .array);
    try std.testing.expectEqual(@as(usize, 1), tree.array.items.len);
    const parent = tree.array.items[0];
    try std.testing.expect(Case.jsonEqual(first, try Case.field(parent, "entry")));
    const children = try Case.field(parent, "children");
    try std.testing.expect(children == .array);
    try std.testing.expectEqual(@as(usize, 1), children.array.items.len);
    try std.testing.expect(Case.jsonEqual(last, try Case.field(children.array.items[0], "entry")));
    try std.testing.expectEqualStrings(try Case.text(entries_data, "leafId"), try Case.text(tree_data, "leafId"));

    const forkable = try Case.field(try byCommand(out, "get_fork_messages"), "messages");
    try std.testing.expect(forkable == .array);
    try std.testing.expectEqual(@as(usize, 1), forkable.array.items.len);
    try std.testing.expectEqualStrings(try Case.text(first, "id"), try Case.text(forkable.array.items[0], "entryId"));
    try std.testing.expectEqualStrings(phrases[0], try Case.text(forkable.array.items[0], "text"));
    const stats = try byCommand(out, "get_session_stats");
    try std.testing.expectEqualStrings(try Case.text(state, "sessionId"), try Case.text(stats, "sessionId"));
    try std.testing.expectEqual(@as(i64, 1), try Case.number(stats, "userMessages"));
    try std.testing.expectEqual(@as(i64, 1), try Case.number(stats, "assistantMessages"));
    try std.testing.expectEqual(@as(i64, 0), try Case.number(stats, "toolCalls"));
    try std.testing.expectEqual(@as(i64, 0), try Case.number(stats, "toolResults"));
    try std.testing.expectEqual(@as(i64, 2), try Case.number(stats, "totalMessages"));
    const counts = try Case.field(stats, "tokens");
    try std.testing.expectEqual(@as(i64, 39), try Case.number(counts, "input"));
    try std.testing.expectEqual(@as(i64, 7), try Case.number(counts, "output"));
    try std.testing.expectEqual(@as(i64, 0), try Case.number(counts, "cacheRead"));
    try std.testing.expectEqual(@as(i64, 0), try Case.number(counts, "cacheWrite"));
    try std.testing.expectEqual(@as(i64, 46), try Case.number(counts, "total"));

    const checkpoint = try ctx.read("read-shape.jsonl");
    const cursor = try std.json.Stringify.valueAlloc(ctx.a, try Case.text(first, "id"), .{});
    const inspect = try std.mem.concat(ctx.a, u8, &.{
        "{\"type\":\"get_entries\",\"id\":\"later\",\"since\":",
        cursor,
        "}\n",
        "{\"type\":\"get_entries\",\"id\":\"missing\",\"since\":\"not-a-real-entry\"}\n",
    });
    const reopened = try ctx.rpc(inspect, &.{ "--session", "read-shape.jsonl", "--no-tools" });
    const replies = try ctx.pick(reopened, "type", "response");
    try std.testing.expectEqual(@as(usize, 2), replies.len);
    const only_later = try ctx.pick(replies, "id", "later");
    const only_missing = try ctx.pick(replies, "id", "missing");
    try std.testing.expectEqual(@as(usize, 1), only_later.len);
    try std.testing.expectEqual(@as(usize, 1), only_missing.len);
    try std.testing.expect(try Case.truth(only_later[0], "success"));
    try std.testing.expect(!(try Case.truth(only_missing[0], "success")));
    const later = try Case.data(only_later[0]);
    const suffix = try Case.field(later, "entries");
    try std.testing.expect(suffix == .array and suffix.array.items.len == 1);
    try std.testing.expect(Case.jsonEqual(last, suffix.array.items[0]));
    try std.testing.expectEqualStrings(try Case.text(entries_data, "leafId"), try Case.text(later, "leafId"));
    try std.testing.expectEqualStrings(checkpoint, try ctx.read("read-shape.jsonl"));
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
