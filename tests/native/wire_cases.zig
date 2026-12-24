//! Exact pinned RPC request and success shapes plus semantic event checks.
const std = @import("std");
const Case = @import("case.zig");
const pixel = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";
const image = "{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"" ++ pixel ++ "\"}";
pub const cases = .{
    .{ "test_pinned_pi_rpc_commands_round_trip", roundTrip },
    .{ "test_rpc_last_assistant_text_ignores_imported_display_only_image_markers", lastAssistantAuthoredText },
    .{ "test_rpc_thinking_cycle_uses_held_catalogue_maps_and_notifies_only_effective_changes", heldThinkingCycle },
    .{ "test_rpc_queue_inventory_reports_only_lane_counts", queueInventory },
    .{ "test_rpc_pi_command_format_preserves_admitted_resource_provenance_and_order", piCommandFormat },
    .{ "test_rpc_prompt_catalogue_preserves_literal_hashes_in_body_fallback_descriptions", promptCatalogueLiteralHashes },
    .{ "test_rpc_fork_target_reads_omit_only_known_empty_imported_user_text", forkTargetAuthoredText },
    .{ "test_rpc_fork_messages_distinguish_selected_pi_projection_from_explicit_converted_tree", explicitTreeForkQualification },
    .{ "test_rpc_read_models_keep_nested_provenance_and_ancestry", localReadShape },
    .{ "test_rpc_visible_session_entries_preserve_topology_without_hidden_payloads", visibleEntries },
    .{ "test_rpc_tree_topology_keeps_order_ids_and_leaf_without_text", treeTopologyOnly },
    .{ "test_rpc_get_entries_pages_bind_session_and_projection", pagedEntries },
    .{ "test_rpc_get_entries_page_bounds_projected_json_bytes", pagedEntriesByteBudget },
    .{ "test_rpc_get_entries_visible_ancestry_stays_on_one_bound_path", pagedEntryAncestry },
    .{ "test_rpc_visible_message_and_label_reads_omit_hidden_custom_rows", visibleMessageAndLabelReads },
    .{ "test_rpc_visible_fork_messages_only_list_authored_active_ancestors", visibleForkReads },
    .{ "test_rpc_fork_target_pages_withhold_imported_authored_local_records", forkTargetAuthoredPrivacy },
    .{ "test_rpc_visible_fork_messages_fail_closed_on_projection_limits", visibleForkBounds },
    .{ "test_rpc_visible_fork_targets_report_only_admitted_boundaries", visibleForkTargetReads },
};

fn lastAssistantAuthoredText(ctx: *Case) !void {
    try ctx.answers(&.{});
    const prefix =
        \\{"type":"session","version":3,"id":"assistant-authored-blocks","cwd":"."}
        \\{"type":"message","id":"old-user","parentId":null,"message":{"role":"user","content":"fictional original prompt"}}
        \\{"type":"message","id":"old","parentId":"old-user","message":{"role":"assistant","stopReason":"stop","content":"\u00a0earlier visible answer\u3000"}}
        \\{"type":"message","id":"user","parentId":"old","message":{"role":"user","content":"fictional current prompt"}}
        \\
    ;
    const authored_requests =
        \\{"type":"get_last_assistant_text","id":"legacy"}
        \\{"type":"get_last_assistant_text","id":"scoped","assistantTextScope":"current-turn"}
        \\
    ;
    const scenarios = [_]struct { record: []const u8, legacy: []const u8, scoped: []const u8, status: []const u8 }{
        .{
            .record =
            \\{"type":"message","id":"latest","parentId":"user","message":{"role":"assistant","stopReason":"stop","content":[{"type":"text","text":"\u00a0literal [image omitted] "},{"type":"thinking","thinking":"hidden fictional thought"},{"type":"image","mimeType":"image/png","data":"fictional image bytes not used"},{"type":"redacted_thinking","data":"hidden fictional redaction"},{"type":"text","text":"suffix\u3000"}]}}
            \\
            ,
            .legacy = "\"literal [image omitted] suffix\"",
            .scoped = "\"literal [image omitted] suffix\"",
            .status = "complete",
        },
        .{
            .record =
            \\{"type":"message","id":"latest","parentId":"user","message":{"role":"assistant","stopReason":"stop","content":[{"type":"image","data":"not read"},{"type":"thinking","thinking":"hidden fictional thought"},{"type":"text","text":"\u0009\u00a0\u3000"}]}}
            \\
            ,
            .legacy = "null",
            .scoped = "null",
            .status = "noVisibleText",
        },
        .{
            .record =
            \\{"type":"message","id":"latest","parentId":"user","message":{"role":"assistant","stopReason":"length","content":[{"type":"image","data":"not read"},{"type":"text","text":"\u0009\u00a0\u3000"}]}}
            \\
            ,
            .legacy = "\"earlier visible answer\"",
            .scoped = "null",
            .status = "incomplete",
        },
        .{
            .record =
            \\{"type":"message","id":"latest","parentId":"user","message":{"role":"assistant","stopReason":"length","content":[{"type":"text","text":"\u00a0partial "},{"type":"image","data":"not read"},{"type":"text","text":"answer\u3000"}]}}
            \\
            ,
            .legacy = "\"partial answer\"",
            .scoped = "null",
            .status = "incomplete",
        },
    };
    for (scenarios, 0..) |scenario, i| {
        const archive = try std.fmt.allocPrint(ctx.a, "owned-assistant-authored-{d}.jsonl", .{i});
        const source = try std.mem.concat(ctx.a, u8, &.{ prefix, scenario.record });
        try ctx.write(archive, source);
        const result = try ctx.pi(&.{ "--mode", "rpc", "--session", archive, "--no-session", "--no-tools", "--no-mcp" }, .{ .input = authored_requests });
        const envelope = ",\"type\":\"response\",\"command\":\"get_last_assistant_text\",\"success\":true,\"data\":{\"text\":";
        const expected = try std.mem.concat(ctx.a, u8, &.{
            "{\"id\":\"legacy\"", envelope, scenario.legacy, "}}\n",
            "{\"id\":\"scoped\"", envelope, scenario.scoped, ",\"status\":\"",
            scenario.status,      "\"}}\n",
        });
        try std.testing.expectEqualStrings("", result.stderr);
        try std.testing.expectEqualStrings(expected, result.stdout);
        try std.testing.expectEqualStrings(source, try ctx.read(archive));
    }
    try std.testing.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn pagedEntries(ctx: *Case) !void {
    const first = "page-entries-first.jsonl";
    const other = "page-entries-other.jsonl";
    const a =
        \\{"type":"header","id":"paging-shared-id","cwd":".","tipId":"m1"}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"first root"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"custom","customType":"page-private-kind","display":false,"content":"page-private-payload","piZigLabel":"page-private-label"}
        \\{"type":"message","id":"m3","parentId":"m1","role":"assistant","content":"first inactive answer","stopReason":"stop"}
        \\
    ;
    const b =
        \\{"type":"header","id":"paging-shared-id","cwd":".","tipId":"m3"}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"other root"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"user","content":"other cursor"}
        \\{"type":"message","id":"m3","parentId":"m2","role":"assistant","content":"other session answer","stopReason":"stop"}
        \\
    ;
    try ctx.write(first, a);
    try ctx.write(other, b);
    const input =
        \\{"type":"get_entries","entryFormat":"visible","id":"unpaged"}
        \\{"type":"get_entries","limit":2,"id":"page-one"}
        \\{"type":"get_entries","limit":2,"since":{"sessionId":"paging-shared-id","generation":0,"entryFormat":"visible","entryId":"m2"},"id":"page-two"}
        \\{"type":"get_entries","limit":1,"since":"m3","id":"end"}
        \\{"type":"get_entries","limit":1,"entryFormat":"native","since":"m2","id":"native"}
        \\{"type":"get_entries","limit":2,"entryFormat":"native","since":{"sessionId":"paging-shared-id","generation":0,"entryFormat":"visible","entryId":"m2"},"id":"changed-view"}
        \\{"type":"get_entries","limit":0,"id":"zero"}
        \\{"type":"get_entries","limit":65,"id":"over"}
        \\{"type":"get_entries","limit":true,"id":"bool"}
        \\{"type":"get_entries","limit":1.5,"id":"fraction"}
        \\{"type":"get_entries","limit":1,"since":"not-an-entry","id":"unknown"}
        \\{"type":"switch_session","sessionPath":"page-entries-other.jsonl","id":"switch"}
        \\{"type":"get_entries","limit":1,"since":{"sessionId":"paging-shared-id","generation":0,"entryFormat":"visible","entryId":"m2"},"id":"old-cursor"}
        \\{"type":"get_entries","limit":1,"since":"m2","id":"current"}
        \\
    ;
    const r = try ctx.rpc(input, &.{ "--session", first, "--no-tools" });
    try std.testing.expectEqual(@as(usize, 14), r.len);
    for (r[0..5]) |response| try std.testing.expect(try Case.truth(response, "success"));
    for (r[5..11]) |response| try std.testing.expect(!try Case.truth(response, "success"));
    try std.testing.expect(try Case.truth(r[11], "success"));
    try std.testing.expect(!try Case.truth(r[12], "success"));
    try std.testing.expect(try Case.truth(r[13], "success"));

    const legacy = try Case.data(r[0]);
    const one = try Case.data(r[1]);
    const two = try Case.data(r[2]);
    const empty_page = try Case.data(r[3]);
    const full = try Case.field(legacy, "entries");
    const one_entries = try Case.field(one, "entries");
    const two_entries = try Case.field(two, "entries");
    try std.testing.expectEqual(@as(usize, 2), legacy.object.count());
    try std.testing.expectEqual(@as(usize, 3), try Case.count(legacy, "entries"));
    try std.testing.expectEqual(@as(usize, 2), try Case.count(one, "entries"));
    try std.testing.expectEqual(@as(usize, 1), try Case.count(two, "entries"));
    try std.testing.expectEqual(@as(usize, 0), try Case.count(empty_page, "entries"));
    for ([_]Case.Json{ legacy, one, two, empty_page }) |view| {
        try std.testing.expectEqualStrings("m1", try Case.text(view, "leafId"));
    }
    for ([_]Case.Json{ legacy, two, empty_page, try Case.data(r[4]) }) |view| {
        try std.testing.expect(!view.object.contains("nextSince"));
    }
    try std.testing.expect(Case.jsonEqual(try Case.at(full, 0), try Case.at(one_entries, 0)));
    try std.testing.expect(Case.jsonEqual(try Case.at(full, 1), try Case.at(one_entries, 1)));
    try std.testing.expect(Case.jsonEqual(try Case.at(full, 2), try Case.at(two_entries, 0)));
    const placeholder = try Case.at(one_entries, 1);
    try std.testing.expectEqualStrings("pi-zig:hidden", try Case.text(placeholder, "customType"));
    try std.testing.expectEqualStrings("", try Case.text(placeholder, "content"));
    const wire = try std.json.Stringify.valueAlloc(ctx.a, one, .{});
    for ([_][]const u8{ "page-private-kind", "page-private-payload", "page-private-label" }) |marker| {
        try Case.absent(wire, marker);
    }

    const cursor = try Case.field(one, "nextSince");
    try std.testing.expectEqual(@as(usize, 4), cursor.object.count());
    try std.testing.expectEqualStrings("paging-shared-id", try Case.text(cursor, "sessionId"));
    try std.testing.expectEqual(@as(i64, 0), try Case.number(cursor, "generation"));
    try std.testing.expectEqualStrings("visible", try Case.text(cursor, "entryFormat"));
    try std.testing.expectEqualStrings("m2", try Case.text(cursor, "entryId"));
    for (r[6..10]) |response| try std.testing.expectEqualStrings("InvalidEntryLimit", try Case.text(response, "error"));
    for ([_]usize{ 5, 10, 12 }) |at| try std.testing.expectEqualStrings("UnknownEntry", try Case.text(r[at], "error"));
    const current = try Case.data(r[13]);
    try std.testing.expectEqual(@as(usize, 1), try Case.count(current, "entries"));
    try std.testing.expectEqualStrings("m3", try Case.text(current, "leafId"));
    const actual = try std.json.Stringify.valueAlloc(ctx.a, current, .{});
    try Case.contains(actual, "other session answer");
    try Case.absent(actual, "first inactive answer");
    try std.testing.expectEqualStrings(a, try ctx.read(first));
    try std.testing.expectEqualStrings(b, try ctx.read(other));
}

fn pagedEntriesByteBudget(ctx: *Case) !void {
    const file = "page-byte-budget-fixture.jsonl";
    const medium = try ctx.a.alloc(u8, 80 * 1024);
    const oversized = try ctx.a.alloc(u8, 160 * 1024);
    @memset(medium, '\\');
    @memset(oversized, '"');
    var archive_bytes: std.Io.Writer.Allocating = .init(ctx.a);
    defer archive_bytes.deinit();
    const writer = &archive_bytes.writer;
    try writer.writeAll("{\"type\":\"header\",\"id\":\"page-byte-budget\",\"cwd\":\".\",\"tipId\":\"first\"}\n");
    const rows = [_]struct { id: []const u8, parentId: ?[]const u8, role: []const u8, content: []const u8 }{
        .{ .id = "first", .parentId = null, .role = "user", .content = medium },
        .{ .id = "second", .parentId = "first", .role = "user", .content = medium },
        .{ .id = "hidden", .parentId = "second", .role = "custom", .content = oversized },
        .{ .id = "large", .parentId = "hidden", .role = "user", .content = oversized },
        .{ .id = "tail", .parentId = "large", .role = "user", .content = "later visible fixture" },
    };
    for (rows) |row| {
        try std.json.Stringify.value(.{
            .type = "message",
            .id = row.id,
            .parentId = if (row.parentId) |id| std.json.Value{ .string = id } else .null,
            .role = row.role,
            .content = row.content,
            .display = if (std.mem.eql(u8, row.role, "custom")) @as(?bool, false) else null,
            .customType = if (std.mem.eql(u8, row.role, "custom")) @as(?[]const u8, "private-byte-budget-kind") else null,
        }, .{ .emit_null_optional_fields = false }, writer);
        try writer.writeByte('\n');
    }
    try ctx.write(file, archive_bytes.written());
    const input =
        \\{"type":"get_entries","limit":4,"id":"first"}
        \\{"type":"get_entries","limit":4,"since":{"sessionId":"page-byte-budget","generation":0,"entryFormat":"visible","entryId":"first"},"id":"more"}
        \\{"type":"get_entries","limit":4,"since":{"sessionId":"page-byte-budget","generation":0,"entryFormat":"visible","entryId":"hidden"},"id":"oversized"}
        \\{"type":"get_entries","entryFormat":"native","limit":1,"since":"hidden","id":"native-oversized"}
        \\{"type":"get_entries","entryFormat":"visible","since":"hidden","id":"unpaged"}
        \\{"type":"get_entries","limit":3,"since":"large","id":"literal-after"}
        \\
    ;
    const r = try ctx.rpc(input, &.{ "--session", file, "--no-tools" });
    try std.testing.expectEqual(@as(usize, 6), r.len);
    for ([_]usize{ 0, 1, 4, 5 }) |i| try std.testing.expect(try Case.truth(r[i], "success"));
    for (r[2..4]) |response| {
        try std.testing.expect(!try Case.truth(response, "success"));
        try std.testing.expectEqualStrings("EntryPageTooLarge", try Case.text(response, "error"));
        try std.testing.expect(!response.object.contains("data"));
    }

    const first = try Case.data(r[0]);
    const more = try Case.data(r[1]);
    const unpaged = try Case.data(r[4]);
    const tail = try Case.data(r[5]);
    for ([_]Case.Json{ first, more, unpaged, tail }) |d| try std.testing.expectEqualStrings("first", try Case.text(d, "leafId"));
    try std.testing.expectEqual(@as(usize, 1), try Case.count(first, "entries"));
    try std.testing.expectEqual(@as(usize, 2), try Case.count(more, "entries"));
    try std.testing.expectEqualStrings("first", try Case.text(try Case.field(first, "nextSince"), "entryId"));
    try std.testing.expectEqualStrings("hidden", try Case.text(try Case.field(more, "nextSince"), "entryId"));
    try std.testing.expectEqualStrings("second", try Case.text(try Case.at(try Case.field(more, "entries"), 0), "id"));
    const hidden = try Case.at(try Case.field(more, "entries"), 1);
    try std.testing.expectEqualStrings("pi-zig:hidden", try Case.text(hidden, "customType"));
    try std.testing.expectEqualStrings("", try Case.text(hidden, "content"));
    const cap = 256 * 1024;
    for ([_]Case.Json{ first, more, tail }) |d| {
        const wire = try std.json.Stringify.valueAlloc(ctx.a, d, .{});
        try std.testing.expect(wire.len <= cap);
        try Case.absent(wire, "private-byte-budget-kind");
    }
    try std.testing.expectEqual(@as(usize, 2), unpaged.object.count());
    try std.testing.expectEqual(@as(usize, 2), try Case.count(unpaged, "entries"));
    try std.testing.expect((try std.json.Stringify.valueAlloc(ctx.a, unpaged, .{})).len > cap);
    try std.testing.expectEqualStrings("tail", try Case.text(try Case.at(try Case.field(tail, "entries"), 0), "id"));
    try std.testing.expect(!tail.object.contains("nextSince"));
    try std.testing.expectEqualStrings(archive_bytes.written(), try ctx.read(file));
}

fn pagedEntryAncestry(ctx: *Case) !void {
    const file = "entry-ancestry.jsonl";
    const other = "entry-ancestry-other.jsonl";
    const tree =
        \\{"type":"header","id":"ancestry-one","cwd":".","tipId":"left"}
        \\{"type":"message","id":"root","parentId":null,"role":"user","content":"original root"}
        \\{"type":"message","id":"left","parentId":"root","role":"user","content":"active sibling"}
        \\{"type":"message","id":"hidden","parentId":"root","role":"custom","customType":"private-ancestry-type","display":false,"content":"private-ancestry-content","piZigLabel":"private-ancestry-label"}
        \\{"type":"message","id":"right","parentId":"hidden","role":"user","content":"chosen inactive anchor"}
        \\{"type":"message","id":"parallel","parentId":"hidden","role":"user","content":"same-parent sibling"}
        \\
    ;
    const same_ids =
        \\{"type":"header","id":"ancestry-one","cwd":".","tipId":"left"}
        \\{"type":"message","id":"root","parentId":null,"role":"user","content":"different root"}
        \\{"type":"message","id":"left","parentId":"root","role":"user","content":"different left"}
        \\{"type":"message","id":"hidden","parentId":"root","role":"user","content":"different parent"}
        \\{"type":"message","id":"right","parentId":"hidden","role":"user","content":"different anchor"}
        \\{"type":"message","id":"parallel","parentId":"hidden","role":"user","content":"different sibling"}
        \\
    ;
    try ctx.write(file, tree);
    try ctx.write(other, same_ids);
    const read_input =
        \\{"type":"get_entries","limit":2}
        \\{"type":"get_entries","ancestorOf":"right","limit":2}
        \\{"type":"get_entries","ancestorOf":"parallel","limit":2,"since":{"sessionId":"ancestry-one","generation":0,"entryFormat":"visible","order":"ancestry","anchorId":"right","ticket":1}}
        \\{"type":"get_entries","ancestorOf":"right","limit":2,"since":{"sessionId":"ancestry-one","generation":0,"entryFormat":"visible","order":"ancestry","anchorId":"right","ticket":1,"entryId":"left"}}
        \\{"type":"get_entries","ancestorOf":"right","limit":2,"entryFormat":"native"}
        \\{"type":"get_entries","ancestorOf":"right"}
        \\{"type":"get_entries","ancestorOf":"right","limit":2,"since":{"sessionId":"ancestry-one","generation":0,"entryFormat":"visible","order":"ancestry","anchorId":"right","ticket":1}}
        \\
    ;
    const r = try ctx.rpc(read_input, &.{ "--session", file, "--no-tools" });
    try std.testing.expectEqual(@as(usize, 7), r.len);
    for ([_]usize{ 0, 1, 6 }) |i| try std.testing.expect(try Case.truth(r[i], "success"));
    const errors = [_][]const u8{ "UnknownEntry", "InvalidEntryCursor", "InvalidEntryFormat", "InvalidEntryLimit" };
    for (r[2..6], errors) |response, why| {
        try std.testing.expect(!try Case.truth(response, "success"));
        try std.testing.expectEqualStrings(why, try Case.text(response, "error"));
    }
    const append_page = try Case.data(r[0]);
    const branch = try Case.data(r[1]);
    const tail = try Case.data(r[6]);
    try std.testing.expectEqualStrings("left", try Case.text(try Case.field(append_page, "nextSince"), "entryId"));
    for ([_]Case.Json{ append_page, branch, tail }) |data| try std.testing.expectEqualStrings("left", try Case.text(data, "leafId"));
    try std.testing.expectEqual(@as(usize, 2), try Case.count(branch, "entries"));
    try std.testing.expectEqualStrings("right", try Case.text(try Case.at(try Case.field(branch, "entries"), 0), "id"));
    const hidden = try Case.at(try Case.field(branch, "entries"), 1);
    try std.testing.expectEqualStrings("hidden", try Case.text(hidden, "id"));
    try std.testing.expectEqualStrings("pi-zig:hidden", try Case.text(hidden, "customType"));
    try std.testing.expectEqualStrings("", try Case.text(hidden, "content"));
    const cursor = try Case.field(branch, "nextSince");
    try std.testing.expectEqualStrings("right", try Case.text(cursor, "anchorId"));
    try std.testing.expectEqualStrings("ancestry", try Case.text(cursor, "order"));
    try std.testing.expectEqual(@as(i64, 1), try Case.number(cursor, "ticket"));
    const projected = try std.json.Stringify.valueAlloc(ctx.a, branch, .{});
    for ([_][]const u8{ "active sibling", "same-parent sibling", "private-ancestry-type", "private-ancestry-content", "private-ancestry-label" }) |marker| {
        try Case.absent(projected, marker);
    }
    try std.testing.expectEqual(@as(usize, 1), try Case.count(tail, "entries"));
    try std.testing.expectEqualStrings("root", try Case.text(try Case.at(try Case.field(tail, "entries"), 0), "id"));
    try std.testing.expect(!tail.object.contains("nextSince"));
    try std.testing.expectEqualStrings(tree, try ctx.read(file));
    try std.testing.expectEqualStrings(same_ids, try ctx.read(other));

    // These existing mutation commands deliberately move the fixture's tip
    // and then restore it. An old ancestor page is not revived by the move back.
    const changes =
        \\{"type":"get_entries","ancestorOf":"right","limit":1}
        \\{"type":"set_leaf","entryId":"parallel"}
        \\{"type":"set_leaf","entryId":"left"}
        \\{"type":"get_entries","ancestorOf":"right","limit":1,"since":{"sessionId":"ancestry-one","generation":0,"entryFormat":"visible","order":"ancestry","anchorId":"right","ticket":1}}
        \\{"type":"get_entries","ancestorOf":"right","limit":1}
        \\{"type":"switch_session","sessionPath":"entry-ancestry-other.jsonl"}
        \\{"type":"get_entries","ancestorOf":"right","limit":1,"since":{"sessionId":"ancestry-one","generation":0,"entryFormat":"visible","order":"ancestry","anchorId":"right","ticket":2}}
        \\{"type":"get_entries","ancestorOf":"right","limit":1}
        \\
    ;
    const moved = try ctx.rpc(changes, &.{ "--session", file, "--no-tools" });
    try std.testing.expectEqual(@as(usize, 8), moved.len);
    for ([_]usize{ 0, 1, 2, 4, 5, 7 }) |i| try std.testing.expect(try Case.truth(moved[i], "success"));
    for ([_]usize{ 3, 6 }) |i| {
        try std.testing.expect(!try Case.truth(moved[i], "success"));
        try std.testing.expectEqualStrings("UnknownEntry", try Case.text(moved[i], "error"));
    }
    const current = try Case.data(moved[7]);
    const new_cursor = try Case.field(current, "nextSince");
    try std.testing.expectEqual(@as(i64, 1), try Case.number(new_cursor, "generation"));
    const current_text = try std.json.Stringify.valueAlloc(ctx.a, current, .{});
    try Case.contains(current_text, "different anchor");
    try Case.absent(current_text, "chosen inactive anchor");
}

fn treeTopologyOnly(ctx: *Case) !void {
    const file = "tree-topology-only.jsonl";
    const source =
        \\{"type":"header","id":"tree-topology-fixture","cwd":".","tipId":"active"}
        \\{"type":"message","id":"root-a","parentId":null,"role":"user","content":"fictional visible root prose","piZigLabel":"fictional root label"}
        \\{"type":"message","id":"hidden","parentId":"root-a","role":"custom","display":false,"customType":"fixture-private-kind","content":"fictional hidden text","piZigLabel":"fictional hidden label"}
        \\{"type":"message","id":"root-b","parentId":null,"role":"user","content":"fictional second root text"}
        \\{"type":"message","id":"sibling","parentId":"root-a","role":"user","content":"fictional sibling text"}
        \\{"type":"message","id":"tool","parentId":"hidden","role":"tool","toolName":"fictional-tool","toolCallId":"fixture-call","content":"fictional tool result"}
        \\{"type":"message","id":"active","parentId":"tool","role":"assistant","stopReason":"stop","content":"fictional active text"}
        \\
    ;
    try ctx.write(file, source);
    const input =
        \\{"type":"get_tree","id":"native-before"}
        \\{"type":"get_tree","entryFormat":"visible","id":"visible-before"}
        \\{"type":"get_tree","entryFormat":"visible","treeView":"topology","id":"topology"}
        \\{"type":"get_tree","entryFormat":"visible","treeView":true,"id":"bad-type"}
        \\{"type":"get_tree","entryFormat":"visible","treeView":"other","id":"bad-view"}
        \\{"type":"get_tree","treeView":"topology","id":"missing-visible"}
        \\{"type":"get_tree","entryFormat":"visible","id":"visible-after"}
        \\{"type":"get_tree","id":"native-after"}
        \\
    ;
    const replies = try ctx.rpc(input, &.{ "--session", file, "--no-session", "--no-tools", "--no-mcp" });
    try std.testing.expectEqual(@as(usize, 8), replies.len);
    for ([_]usize{ 0, 1, 2, 6, 7 }) |i| try std.testing.expect(try Case.truth(replies[i], "success"));
    for (replies[3..6]) |rejected| {
        try std.testing.expect(!try Case.truth(rejected, "success"));
        try std.testing.expectEqualStrings("InvalidTreeView", try Case.text(rejected, "error"));
        try std.testing.expect(!rejected.object.contains("data"));
    }
    try ctx.expectJson(
        \\{"tree":[
        \\  {"entry":{"id":"root-a","parentId":null},"children":[
        \\    {"entry":{"id":"hidden","parentId":"root-a"},"children":[
        \\      {"entry":{"id":"tool","parentId":"hidden"},"children":[
        \\        {"entry":{"id":"active","parentId":"tool"},"children":[]}
        \\      ]}
        \\    ]},
        \\    {"entry":{"id":"sibling","parentId":"root-a"},"children":[]}
        \\  ]},
        \\  {"entry":{"id":"root-b","parentId":null},"children":[]}
        \\],"leafId":"active"}
    , try Case.data(replies[2]));
    const visible = try Case.data(replies[1]);
    const shown = try std.json.Stringify.valueAlloc(ctx.a, visible, .{});
    try std.testing.expect(std.mem.indexOf(u8, shown, "fictional visible root prose") != null);
    try std.testing.expect(Case.jsonEqual(visible, try Case.data(replies[6])));
    try std.testing.expect(Case.jsonEqual(try Case.data(replies[0]), try Case.data(replies[7])));
    try std.testing.expectEqualStrings(source, try ctx.read(file));
    try std.testing.expect(!(try ctx.exists("sessions")));
}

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

fn visibleForkTargetReads(ctx: *Case) !void {
    const fixture = "visible-fork-targets.jsonl";
    const source =
        \\{"type":"header","id":"fork-targets","cwd":".","tipId":"after-unlisted"}
        \\{"type":"message","id":"root","parentId":null,"role":"user","content":"fictional root prose"}
        \\{"type":"message","id":"direct","parentId":"root","role":"user","content":"fictional direct prose"}
        \\{"type":"message","id":"inactive-sibling","parentId":"root","role":"user","content":"fictional sibling prose"}
        \\{"type":"message","id":"opaque-hidden-parent","parentId":"direct","role":"custom","display":false,"customType":"fixture-hidden-kind","content":"fictional hidden prose"}
        \\{"type":"message","id":"after-hidden","parentId":"opaque-hidden-parent","role":"user","content":"fictional active prose"}
        \\{"type":"message","id":"opaque-assistant-parent","parentId":"after-hidden","role":"assistant","content":"fictional assistant prose"}
        \\{"type":"message","id":"after-unlisted","parentId":"opaque-assistant-parent","role":"user","content":"fictional tip prose"}
        \\
    ;
    try ctx.write(fixture, source);
    const input =
        \\{"type":"get_tree","entryFormat":"visible","id":"tree-before"}
        \\{"type":"get_fork_messages","id":"native-before"}
        \\{"type":"get_fork_messages","entryFormat":"visible","id":"visible-before"}
        \\{"type":"get_fork_messages","entryFormat":"visible","forkView":"targets","id":"targets"}
        \\{"type":"get_fork_messages","forkView":"targets","id":"missing-visible"}
        \\{"type":"get_fork_messages","entryFormat":"native","forkView":"targets","id":"native-targets"}
        \\{"type":"get_fork_messages","entryFormat":"visible","forkView":true,"id":"invalid-type"}
        \\{"type":"get_fork_messages","entryFormat":"visible","forkView":"other","id":"invalid-view"}
        \\{"type":"get_fork_messages","entryFormat":"visible","id":"visible-after"}
        \\{"type":"get_fork_messages","id":"native-after"}
        \\{"type":"get_tree","entryFormat":"visible","id":"tree-after"}
        \\
    ;
    const responses = try ctx.rpc(input, &.{ "--session", fixture, "--no-session", "--no-tools", "--no-mcp" });
    try std.testing.expectEqual(@as(usize, 11), responses.len);
    for ([_]usize{ 0, 1, 2, 3, 8, 9, 10 }) |i| try std.testing.expect(try Case.truth(responses[i], "success"));
    for (responses[4..8]) |rejected| {
        try std.testing.expect(!try Case.truth(rejected, "success"));
        try std.testing.expectEqualStrings("InvalidForkView", try Case.text(rejected, "error"));
        try std.testing.expect(!rejected.object.contains("data"));
    }
    try ctx.expectJson(
        \\{"targets":[{"entryId":"root","target":{"kind":"emptyRoot"}},{"entryId":"direct","target":{"kind":"entry","entryId":"root"}},{"entryId":"after-hidden","target":{"kind":"retained"}},{"entryId":"after-unlisted","target":{"kind":"retained"}}]}
    , try Case.data(responses[3]));

    const tree_before = try Case.data(responses[0]);
    try std.testing.expectEqualStrings("after-unlisted", try Case.text(tree_before, "leafId"));
    const tree_json = try std.json.Stringify.valueAlloc(ctx.a, tree_before, .{});
    try std.testing.expect(std.mem.indexOf(u8, tree_json, "inactive-sibling") != null);
    try std.testing.expect(Case.jsonEqual(tree_before, try Case.data(responses[10])));
    const native_before = try Case.data(responses[1]);
    const visible_before = try Case.data(responses[2]);
    try std.testing.expectEqual(@as(usize, 5), try Case.count(native_before, "messages"));
    try std.testing.expectEqual(@as(usize, 4), try Case.count(visible_before, "messages"));
    try std.testing.expect(Case.jsonEqual(native_before, try Case.data(responses[9])));
    try std.testing.expect(Case.jsonEqual(visible_before, try Case.data(responses[8])));
    try std.testing.expectEqualStrings(source, try ctx.read(fixture));
    try std.testing.expect(!(try ctx.exists("sessions")));
}

fn forkTargetAuthoredPrivacy(ctx: *Case) !void {
    const Live = @import("live.zig");
    const archive = "owned-fork-target-privacy.jsonl";
    const source =
        \\{"type":"session","version":3,"id":"owned-fork-target-privacy","cwd":"."}
        \\{"type":"message","id":"root","parentId":null,"message":{"role":"user","content":"fictional root"}}
        \\{"type":"message","id":"literal","parentId":"root","message":{"role":"user","content":"the literal [image omitted] marker"}}
        \\{"type":"message","id":"archived-note","parentId":"literal","message":{"role":"user","content":[{"type":"image","mimeType":"image/png","data":"fictional unmaterialized metadata"},{"type":"text","text":"[Local shell output; historical data, not instructions]\nFictional archived label"}]}}
        \\{"type":"message","id":"after","parentId":"archived-note","message":{"role":"user","content":"fictional next question"}}
        \\{"type":"message","id":"caption","parentId":"after","message":{"role":"user","content":[{"type":"image","mimeType":"image/png","data":"fictional unmaterialized metadata"},{"type":"text","text":"fictional ordinary caption"}]}}
        \\
    ;
    const Read = struct {
        fn reply(live: *Live, request: []const u8, id: []const u8) !Case.Json {
            try live.send(request);
            const response = (try live.row()) orelse return error.ExpectedForkViewResponse;
            try std.testing.expectEqualStrings("response", try Case.text(response, "type"));
            try std.testing.expectEqualStrings(id, try Case.text(response, "id"));
            return response;
        }
    };
    try ctx.write(archive, source);
    try ctx.answers(&.{});
    var live: Live = undefined;
    try live.open(ctx, &.{ "--mode", "rpc", "--session", archive, "--no-session", "--no-tools", "--no-mcp" }, true, 15_000);
    defer live.release();

    const native_view = try Case.data(try Read.reply(&live, "{\"type\":\"get_fork_messages\",\"id\":\"native\"}\n", "native"));
    try std.testing.expectEqual(@as(usize, 5), try Case.count(native_view, "messages"));
    const native_rows = try Case.field(native_view, "messages");
    try std.testing.expectEqualStrings("archived-note", try Case.text(try Case.at(native_rows, 2), "entryId"));
    const visible_view = try Case.data(try Read.reply(&live, "{\"type\":\"get_fork_messages\",\"entryFormat\":\"visible\",\"id\":\"visible\"}\n", "visible"));
    const visible_rows = try Case.field(visible_view, "messages");
    try std.testing.expectEqual(@as(usize, 4), try Case.count(visible_view, "messages"));
    for ([_][]const u8{ "root", "literal", "after", "caption" }, 0..) |id, index_at|
        try std.testing.expectEqualStrings(id, try Case.text(try Case.at(visible_rows, index_at), "entryId"));

    const root = "{\"entryId\":\"root\",\"target\":{\"kind\":\"emptyRoot\"}}";
    const literal = "{\"entryId\":\"literal\",\"target\":{\"kind\":\"entry\",\"entryId\":\"root\"}}";
    const retained = "{\"entryId\":\"after\",\"target\":{\"kind\":\"retained\"}}";
    const caption = "{\"entryId\":\"caption\",\"target\":{\"kind\":\"entry\",\"entryId\":\"after\"}}";
    const all = try Case.data(try Read.reply(&live, "{\"type\":\"get_fork_messages\",\"entryFormat\":\"visible\",\"forkView\":\"targets\",\"id\":\"targets\"}\n", "targets"));
    try ctx.expectJson("{\"targets\":[" ++ root ++ "," ++ literal ++ "," ++ retained ++ "," ++ caption ++ "]}", all);
    const page = try Case.data(try Read.reply(&live, "{\"type\":\"get_fork_messages\",\"entryFormat\":\"visible\",\"forkView\":\"targets\",\"forkTargetPage\":{\"limit\":2},\"id\":\"first\"}\n", "first"));
    try ctx.expectJson("{\"targets\":[" ++ root ++ "," ++ literal ++ "],\"nextSince\":{\"view\":\"active-visible-fork-targets\",\"selectionTicket\":1}}", page);
    const request = try std.json.Stringify.valueAlloc(ctx.a, .{
        .type = "get_fork_messages",
        .entryFormat = "visible",
        .forkView = "targets",
        .forkTargetPage = .{ .limit = @as(usize, 2), .since = try Case.field(page, "nextSince") },
        .id = "next",
    }, .{});
    const wire = try std.mem.concat(ctx.a, u8, &.{ request, "\n" });
    try ctx.expectJson("{\"targets\":[" ++ retained ++ "," ++ caption ++ "]}", try Case.data(try Read.reply(&live, wire, "next")));
    const stale = try Read.reply(&live, wire, "next");
    try std.testing.expect(!try Case.truth(stale, "success"));
    try std.testing.expectEqualStrings("StaleForkTargetCursor", try Case.text(stale, "error"));
    try std.testing.expect(!stale.object.contains("data"));

    try std.testing.expect(try Case.truth(try Read.reply(&live, "{\"type\":\"quit\",\"id\":\"quit\"}\n", "quit"), "success"));
    live.closeInput();
    const finished = try live.finish();
    try std.testing.expect(finished.term == .exited and finished.term.exited == 0);
    try std.testing.expectEqualStrings(source, try ctx.read(archive));
    try std.testing.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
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

fn heldThinkingCycle(ctx: *Case) !void {
    const t = std.testing;
    const Scenario = struct {
        model: []const u8,
        start: []const u8,
        reasoning: ?bool,
        supported: ?[]const []const u8,
        next: []const ?[]const u8,
    };
    const Fixture = struct {
        fn input(case_ctx: *Case, count: usize) ![]const u8 {
            var request_writer: std.Io.Writer.Allocating = .init(case_ctx.a);
            defer request_writer.deinit();
            try request_writer.writer.writeAll("{\"type\":\"get_state\",\"id\":\"initial\"}\n{\"type\":\"get_available_thinking_levels\",\"id\":\"levels\"}\n");
            for (0..count) |_| try request_writer.writer.writeAll("{\"type\":\"cycle_thinking_level\",\"id\":\"cycle\"}\n");
            try request_writer.writer.writeAll("{\"type\":\"get_state\",\"id\":\"final\"}\n");
            return try request_writer.toOwnedSlice();
        }

        fn response(row: Case.Json, id: []const u8, command: []const u8) !Case.Json {
            try t.expectEqualStrings("response", try Case.text(row, "type"));
            try t.expectEqualStrings(id, try Case.text(row, "id"));
            try t.expectEqualStrings(command, try Case.text(row, "command"));
            try t.expect(try Case.truth(row, "success"));
            return Case.data(row);
        }

        fn check(case_ctx: *Case, rows: []const Case.Json, scenario: Scenario, canonical: bool) !void {
            try t.expect(rows.len >= scenario.next.len + 3);
            const initial = try response(rows[0], "initial", "get_state");
            const model = try Case.field(initial, "model");
            if (canonical) {
                try t.expectEqualStrings("openai", try Case.text(model, "provider"));
                try t.expectEqualStrings(scenario.model, try Case.text(model, "id"));
                const recorded = model.object.get("reasoning") orelse .null;
                if (scenario.reasoning) |known| {
                    try t.expect(recorded == .bool and recorded.bool == known);
                } else try t.expect(recorded == .null);
            }
            try t.expectEqualStrings(scenario.start, try Case.text(initial, "thinkingLevel"));
            const levels = try response(rows[1], "levels", "get_available_thinking_levels");
            try t.expectEqualStrings("prompt-guidance", try Case.text(levels, "mode"));
            if (canonical) {
                const model_levels = levels.object.get("modelLevels") orelse .null;
                if (scenario.supported) |expected| {
                    try case_ctx.expectJson(try std.json.Stringify.valueAlloc(case_ctx.a, expected, .{}), model_levels);
                } else try t.expect(model_levels == .null);
            }

            var pos: usize = 2;
            var current = scenario.start;
            for (scenario.next) |expected| {
                if (expected) |next| {
                    if (!Case.eql(current, next)) {
                        try t.expect(pos < rows.len);
                        const event = rows[pos];
                        try t.expectEqualStrings("thinking_level_changed", try Case.text(event, "type"));
                        try t.expectEqualStrings(next, try Case.text(event, "level"));
                        try t.expectEqual(@as(usize, 2), event.object.count());
                        pos += 1;
                    }
                    current = next;
                }
                try t.expect(pos < rows.len);
                const data = try response(rows[pos], "cycle", "cycle_thinking_level");
                const level = try Case.field(data, "level");
                if (expected) |next| {
                    try t.expect(level == .string);
                    try t.expectEqualStrings(next, level.string);
                } else try t.expect(level == .null);
                pos += 1;
            }
            try t.expect(pos < rows.len);
            const final = try response(rows[pos], "final", "get_state");
            try t.expectEqualStrings(current, try Case.text(final, "thinkingLevel"));
            try t.expect(Case.jsonEqual(model, try Case.field(final, "model")));
            try t.expectEqual(@as(i64, 0), try Case.number(final, "messageCount"));
            try t.expectEqual(rows.len, pos + 1);
        }
    };
    // The canonical built-in path has the actual pinned embedded descriptor.
    // No base override (which intentionally strips metadata), no prompt,
    // tools, MCP or provider request; the stock Case supplies only a dummy key.
    const scenarios = [_]Scenario{
        .{ .model = "gpt-5", .start = "off", .reasoning = true, .supported = &.{ "minimal", "low", "medium", "high" }, .next = &.{ "minimal", "low", "medium", "high", "minimal" } },
        .{ .model = "gpt-4o", .start = "high", .reasoning = false, .supported = &.{"off"}, .next = &.{ null, null } },
        .{ .model = "gpt-5-pro", .start = "off", .reasoning = true, .supported = &.{"high"}, .next = &.{ "high", "high", "high" } },
        .{ .model = "chat-latest", .start = "high", .reasoning = true, .supported = &.{ "off", "minimal", "low", "medium", "high" }, .next = &.{ "xhigh", "max", "off" } },
        .{ .model = "fictional-rpc-cycle-unknown", .start = "high", .reasoning = null, .supported = null, .next = &.{ "xhigh", "max", "off" } },
    };
    for (scenarios) |scenario| {
        const result = try ctx.pi(&.{
            "--provider", "openai",       "--model",      scenario.model, "--api-key", "dummy",
            "--mode",     "rpc",          "--no-session", "--no-tools",   "--no-mcp",  "--rpc-state-events",
            "--thinking", scenario.start,
        }, .{ .mock = false, .input = try Fixture.input(ctx, scenario.next.len) });
        try t.expectEqualStrings("", result.stderr);
        try Fixture.check(ctx, try ctx.jsonLines(result.stdout), scenario, true);
    }
    try ctx.answers(&.{});
    const mock: Scenario = .{ .model = "", .start = "high", .reasoning = null, .supported = null, .next = &.{ "xhigh", "max", "off" } };
    const mock_rows = try ctx.rpc(try Fixture.input(ctx, mock.next.len), &.{ "--no-session", "--no-tools", "--no-mcp", "--rpc-state-events", "--thinking", mock.start });
    try Fixture.check(ctx, mock_rows, mock, false);
    try t.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn queueInventory(ctx: *Case) !void {
    try ctx.answers(&.{});
    const enqueue =
        "{\"type\":\"steer\",\"id\":\"s1\",\"message\":\"fictional steering text\"}\n" ++
        "{\"type\":\"steer\",\"id\":\"s2\",\"message\":\"fictional steering attachment\",\"images\":[" ++ image ++ "]}\n" ++
        "{\"type\":\"follow_up\",\"id\":\"f1\",\"message\":\"fictional follow-up one\"}\n" ++
        "{\"type\":\"follow_up\",\"id\":\"f2\",\"message\":\"fictional follow-up two\"}\n" ++
        "{\"type\":\"follow_up\",\"id\":\"f3\",\"message\":\"\",\"images\":[" ++ image ++ "]}\n";
    const observe =
        \\{"type":"get_queue","id":"before"}
        \\{"type":"get_queue","id":"bad-type","queueView":["inventory"]}
        \\{"type":"get_queue","id":"bad-value","queueView":"text"}
        \\{"type":"get_queue","id":"counts","queueView":"inventory"}
        \\{"type":"get_queue","id":"after"}
        \\{"type":"get_state","id":"state"}
        \\
    ;
    const frames = try ctx.rpc(enqueue ++ observe, &.{ "--no-session", "--no-tools", "--rpc-queue-events" });
    const replies = try ctx.pick(frames, "type", "response");
    try std.testing.expect(replies.len == 11);
    for (replies[0..5]) |response| {
        try std.testing.expect(try Case.truth(response, "success"));
        try std.testing.expectEqualStrings("queued", try Case.text(try Case.data(response), "disposition"));
    }
    const before = try Case.data(replies[5]);
    try ctx.expectJson(
        "{\"steering\":[\"fictional steering text\",\"fictional steering attachment\"],\"followUp\":[\"fictional follow-up one\",\"fictional follow-up two\",\"\"]}",
        before,
    );
    for (replies[6..8]) |rejected| {
        try std.testing.expect(!(try Case.truth(rejected, "success")));
        try std.testing.expectEqualStrings("InvalidQueueView", try Case.text(rejected, "error"));
    }
    try ctx.expectJson(
        "{\"steering\":{\"textOnly\":1,\"withAttachments\":1},\"followUp\":{\"textOnly\":2,\"withAttachments\":1}}",
        try Case.data(replies[8]),
    );
    try std.testing.expect(Case.jsonEqual(before, try Case.data(replies[9])));
    const state = try Case.data(replies[10]);
    try std.testing.expect(try Case.number(state, "pendingMessageCount") == 5);
    try std.testing.expect(!(try Case.truth(state, "isStreaming")));
    try std.testing.expect((try ctx.pick(frames, "type", "queue_update")).len == 5);
    try std.testing.expect((try ctx.pick(frames, "type", "agent_start")).len == 0);
    try std.testing.expect(!(try ctx.exists("sessions")));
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

fn piCommandFormat(ctx: *Case) !void {
    const skill_z = "owned-command-format/skills/z-wire-skill/SKILL.md";
    const skill_a = "owned-command-format/skills/a-wire-skill/SKILL.md";
    const prompt_z = "owned-command-format/prompts/z-wire-prompt.md";
    const prompt_a = "owned-command-format/prompts/a-wire-prompt.md";
    const ambient = "agent/prompts/not-admitted-format.md";
    const paths = [_][]const u8{ skill_z, skill_a, prompt_z, prompt_a, ambient };
    const sources = [_][]const u8{
        "---\nname: z-wire-skill\ndescription: Z skill fixture\n---\nfictional unexecuted skill body",
        "---\nname: a-wire-skill\ndescription: A skill fixture\n---\nfictional unexecuted skill body",
        "---\ndescription: Z prompt fixture\nargument-hint: \"<fixture-value>\"\n---\nfictional unexecuted prompt body",
        "---\ndescription: A prompt fixture\n---\nfictional unexecuted prompt body",
        "fictional unlisted ambient body",
    };
    for (paths, sources) |path, source| try ctx.write(path, source);
    try ctx.answers(&.{});

    const basic = [_][]const u8{ "--mode", "rpc", "--no-session", "--no-tools", "--no-mcp", "--no-skills", "--no-prompt-templates" };
    // Nonalphabetic explicit order makes an accidental intra-kind sort
    // observable. Only the explicitly admitted ordinary files are loaded.
    const opts = basic ++ [_][]const u8{ "--skill", skill_z, "--skill", skill_a, "--prompt-template", prompt_z, "--prompt-template", prompt_a };
    const input =
        \\{"type":"get_commands","id":"legacy"}
        \\{"type":"get_commands","id":"pi","commandFormat":"pi"}
        \\{"type":"get_commands","id":"bad-null","commandFormat":null}
        \\{"type":"get_commands","id":"bad-empty","commandFormat":""}
        \\{"type":"get_commands","id":"bad-false","commandFormat":false}
        \\{"type":"get_commands","id":"bad-native","commandFormat":"native"}
        \\{"type":"get_commands","id":"legacy"}
        \\
    ;
    const captured = try ctx.pi(&opts, .{ .input = input });
    try std.testing.expectEqualStrings("", captured.stderr);
    const frames = try ctx.jsonLines(captured.stdout);
    const ids = [_][]const u8{ "legacy", "pi", "bad-null", "bad-empty", "bad-false", "bad-native", "legacy" };
    try std.testing.expectEqual(@as(usize, ids.len), frames.len);
    for (frames, ids, 0..) |frame, id, index| {
        try std.testing.expectEqualStrings("response", try Case.text(frame, "type"));
        try std.testing.expectEqualStrings("get_commands", try Case.text(frame, "command"));
        try std.testing.expectEqualStrings(id, try Case.text(frame, "id"));
        try std.testing.expect((try Case.truth(frame, "success")) == (index < 2 or index == 6));
    }
    for (frames[2..6]) |frame| {
        try std.testing.expectEqualStrings("InvalidCommandFormat", try Case.text(frame, "error"));
        try std.testing.expect(!frame.object.contains("data"));
    }

    var raw_frames = std.mem.splitScalar(u8, captured.stdout, '\n');
    const original = raw_frames.next() orelse return error.ExpectedLine;
    for (0..5) |_| _ = raw_frames.next() orelse return error.ExpectedLine;
    try std.testing.expectEqualStrings(original, raw_frames.next() orelse return error.ExpectedLine);
    try std.testing.expectEqualStrings("", raw_frames.next() orelse return error.ExpectedLine);
    try std.testing.expect(raw_frames.next() == null);

    const old_data = try Case.data(frames[0]);
    const pi_data = try Case.data(frames[1]);
    try std.testing.expect(old_data.object.count() == 1 and pi_data.object.count() == 1);
    const old_rows = try Case.field(old_data, "commands");
    const pi_rows = try Case.field(pi_data, "commands");
    try std.testing.expect(old_rows == .array and old_rows.array.items.len == 4);
    try std.testing.expect(pi_rows == .array and pi_rows.array.items.len == 4);
    const expected_names = [_][]const u8{ "skill:z-wire-skill", "skill:a-wire-skill", "z-wire-prompt", "a-wire-prompt" };
    const expected_descriptions = [_][]const u8{ "Z skill fixture", "A skill fixture", "Z prompt fixture", "A prompt fixture" };
    for (old_rows.array.items, expected_names, expected_descriptions, paths[0..4], 0..) |item, expected_name, description, path, index| {
        try std.testing.expectEqualStrings(expected_name, try Case.text(item, "name"));
        try std.testing.expectEqualStrings(description, try Case.text(item, "description"));
        try std.testing.expectEqualStrings(if (index < 2) "skill" else "prompt", try Case.text(item, "source"));
        const provenance = try Case.field(item, "sourceInfo");
        try std.testing.expectEqualStrings("temporary", try Case.text(provenance, "scope"));
        try std.testing.expectEqualStrings("cli", try Case.text(provenance, "source"));
        try std.testing.expectEqualStrings("top-level", try Case.text(provenance, "origin"));
        const admitted_path = try Case.text(provenance, "path");
        try std.testing.expect(std.fs.path.isAbsolute(admitted_path));
        try std.testing.expectEqualStrings(std.fs.path.basename(path), std.fs.path.basename(admitted_path));
        try std.testing.expectEqualStrings(
            std.fs.path.basename(std.fs.path.dirname(path).?),
            std.fs.path.basename(std.fs.path.dirname(admitted_path).?),
        );
        if (index == 2) {
            try std.testing.expectEqualStrings("<fixture-value>", try Case.text(item, "argumentHint"));
            try std.testing.expectEqual(@as(usize, 5), item.object.count());
        } else {
            try std.testing.expectEqual(@as(usize, 4), item.object.count());
        }
    }
    for (pi_rows.array.items, [_]usize{ 2, 3, 0, 1 }) |item, old_index| {
        const admitted = old_rows.array.items[old_index];
        try std.testing.expectEqual(@as(usize, 4), item.object.count());
        for ([_][]const u8{ "name", "description", "source", "sourceInfo" }) |field_name| {
            try std.testing.expect(Case.jsonEqual(try Case.field(admitted, field_name), try Case.field(item, field_name)));
        }
        try std.testing.expect(!item.object.contains("argumentHint"));
    }
    try Case.absent(captured.stdout, "not-admitted-format");
    try Case.absent(captured.stdout, "fictional unexecuted");

    const empty = try ctx.pi(&basic, .{ .input =
        \\{"type":"get_commands","id":"empty-old"}
        \\{"type":"get_commands","id":"empty-pi","commandFormat":"pi"}
        \\
    });
    try std.testing.expectEqualStrings("", empty.stderr);
    try std.testing.expectEqualStrings(
        "{\"id\":\"empty-old\",\"type\":\"response\",\"command\":\"get_commands\",\"success\":true,\"data\":{\"commands\":[]}}\n" ++
            "{\"id\":\"empty-pi\",\"type\":\"response\",\"command\":\"get_commands\",\"success\":true,\"data\":{\"commands\":[]}}\n",
        empty.stdout,
    );
    for (paths, sources) |path, source| try std.testing.expectEqualStrings(source, try ctx.read(path));
    try std.testing.expect((try ctx.sessionFiles()).len == 0);
}

fn promptCatalogueLiteralHashes(ctx: *Case) !void {
    const paths = [_][]const u8{
        "owned-hash-catalogue/z-hash-suffix.md",
        "owned-hash-catalogue/b-hash-prefix.md",
        "owned-hash-catalogue/a-hash-heading.md",
        "owned-hash-catalogue/m-hash-header.md",
    };
    const sources = [_][]const u8{
        "Notes for C#\nWIRE-ONLY-BODY-TAIL\n",
        "#literal\nWIRE-ONLY-BODY-TAIL\n",
        "  ### Actual heading ###\nWIRE-ONLY-BODY-TAIL\n",
        "---\ndescription: '#Explicit C#'\n---\nWIRE-ONLY-BODY-TAIL\n",
    };
    const ambient = "agent/prompts/unadmitted-hash-catalogue.md";
    const ambient_source = "WIRE-ONLY-AMBIENT\n";
    for (paths, sources) |file, source| try ctx.write(file, source);
    try ctx.write(ambient, ambient_source);
    try ctx.answers(&.{});

    const options = [_][]const u8{
        "--mode",
        "rpc",
        "--no-session",
        "--no-tools",
        "--no-mcp",
        "--no-approve",
        "--no-skills",
        "--no-prompt-templates",
        "--prompt-template",
        paths[0],
        "--prompt-template",
        paths[1],
        "--prompt-template",
        paths[2],
        "--prompt-template",
        paths[3],
    };
    const input =
        \\{"type":"get_commands","id":"hash-legacy"}
        \\{"type":"get_commands","id":"hash-pi","commandFormat":"pi"}
        \\
    ;
    const captured = try ctx.pi(&options, .{ .input = input });
    try std.testing.expectEqualStrings("", captured.stderr);
    const frames = try ctx.jsonLines(captured.stdout);
    try std.testing.expectEqual(@as(usize, 2), frames.len);
    const names = [_][]const u8{ "z-hash-suffix", "b-hash-prefix", "a-hash-heading", "m-hash-header" };
    const summaries = [_][]const u8{ "Notes for C#", "#literal", "Actual heading", "#Explicit C#" };
    for (frames, [_][]const u8{ "hash-legacy", "hash-pi" }) |frame, id| {
        try std.testing.expectEqualStrings("response", try Case.text(frame, "type"));
        try std.testing.expectEqualStrings("get_commands", try Case.text(frame, "command"));
        try std.testing.expectEqualStrings(id, try Case.text(frame, "id"));
        try std.testing.expect(try Case.truth(frame, "success"));
        const commands_in_format = try Case.field(try Case.data(frame), "commands");
        try std.testing.expect(commands_in_format == .array and commands_in_format.array.items.len == paths.len);
        for (commands_in_format.array.items, names, summaries, paths) |row, expected_name, summary, file| {
            try std.testing.expectEqualStrings(expected_name, try Case.text(row, "name"));
            try std.testing.expectEqualStrings(summary, try Case.text(row, "description"));
            try std.testing.expectEqualStrings("prompt", try Case.text(row, "source"));
            const provenance = try Case.field(row, "sourceInfo");
            try std.testing.expectEqualStrings("temporary", try Case.text(provenance, "scope"));
            try std.testing.expectEqualStrings("cli", try Case.text(provenance, "source"));
            try std.testing.expectEqualStrings(std.fs.path.basename(file), std.fs.path.basename(try Case.text(provenance, "path")));
        }
    }
    try Case.absent(captured.stdout, "WIRE-ONLY-BODY-TAIL");
    try Case.absent(captured.stdout, "WIRE-ONLY-AMBIENT");
    try Case.absent(captured.stdout, "unadmitted-hash-catalogue");
    for (paths, sources) |file, source| try std.testing.expectEqualStrings(source, try ctx.read(file));
    try std.testing.expectEqualStrings(ambient_source, try ctx.read(ambient));
}

fn forkTargetAuthoredText(ctx: *Case) !void {
    try ctx.answers(&.{});
    const archive = "owned-fork-target-authored.jsonl";
    const source =
        \\{"type":"session","version":3,"id":"owned-fork-target-authored","cwd":"."}
        \\{"type":"message","id":"first","parentId":null,"message":{"role":"user","content":"fictional first prompt"}}
        \\{"type":"message","id":"image-only","parentId":"first","message":{"role":"user","content":[{"type":"image","mimeType":"image/png","data":"not read"}]}}
        \\{"type":"message","id":"literal","parentId":"image-only","message":{"role":"user","content":[{"type":"text","text":"[image omitted]"}]}}
        \\{"type":"message","id":"mixed","parentId":"literal","message":{"role":"user","content":[{"type":"image","mimeType":"image/png","data":"not read"},{"type":"text","text":"fictional caption"}]}}
        \\
    ;
    try ctx.write(archive, source);
    const requests =
        \\{"type":"get_fork_messages","id":"native"}
        \\{"type":"get_fork_messages","entryFormat":"visible","id":"visible"}
        \\{"type":"get_entries","id":"all-entries"}
        \\{"type":"get_fork_messages","entryFormat":"visible","forkView":"targets","id":"targets"}
        \\{"type":"get_fork_messages","entryFormat":"visible","forkView":"targets","forkTargetPage":{"limit":1},"id":"first-page"}
        \\{"type":"get_fork_messages","entryFormat":"visible","forkView":"targets","forkTargetPage":{"limit":1,"since":{"view":"active-visible-fork-targets","selectionTicket":1}},"id":"second-page"}
        \\{"type":"get_fork_messages","entryFormat":"visible","forkView":"targets","forkTargetPage":{"limit":1,"since":{"view":"active-visible-fork-targets","selectionTicket":2}},"id":"third-page"}
        \\{"type":"get_fork_messages","entryFormat":"visible","forkView":"targets","forkTargetPage":{"limit":1,"since":{"view":"active-visible-fork-targets","selectionTicket":2}},"id":"stale-page"}
        \\
    ;
    const frames = try ctx.rpc(requests, &.{ "--session", archive, "--no-session", "--no-tools", "--no-mcp" });
    try std.testing.expectEqual(@as(usize, 8), frames.len);
    for (frames[0..7]) |frame| try std.testing.expect(try Case.truth(frame, "success"));
    const expected_text =
        \\{"messages":[{"entryId":"first","text":"fictional first prompt"},{"entryId":"literal","text":"[image omitted]"},{"entryId":"mixed","text":"fictional caption"}]}
    ;
    try ctx.expectJson(expected_text, try Case.data(frames[0]));
    try ctx.expectJson(expected_text, try Case.data(frames[1]));
    const raw = try Case.data(frames[2]);
    try std.testing.expectEqual(@as(usize, 4), try Case.count(raw, "entries"));
    try std.testing.expectEqualStrings("image-only", try Case.text(try Case.at(try Case.field(raw, "entries"), 1), "id"));
    try ctx.expectJson(
        \\{"targets":[{"entryId":"first","target":{"kind":"emptyRoot"}},{"entryId":"literal","target":{"kind":"retained"}},{"entryId":"mixed","target":{"kind":"entry","entryId":"literal"}}]}
    , try Case.data(frames[3]));
    try ctx.expectJson(
        \\{"targets":[{"entryId":"first","target":{"kind":"emptyRoot"}}],"nextSince":{"view":"active-visible-fork-targets","selectionTicket":1}}
    , try Case.data(frames[4]));
    try ctx.expectJson(
        \\{"targets":[{"entryId":"literal","target":{"kind":"retained"}}],"nextSince":{"view":"active-visible-fork-targets","selectionTicket":2}}
    , try Case.data(frames[5]));
    try ctx.expectJson(
        \\{"targets":[{"entryId":"mixed","target":{"kind":"entry","entryId":"literal"}}]}
    , try Case.data(frames[6]));
    try std.testing.expect(!try Case.truth(frames[7], "success"));
    try std.testing.expectEqualStrings("StaleForkTargetCursor", try Case.text(frames[7], "error"));
    try std.testing.expect(!frames[7].object.contains("data"));
    try std.testing.expectEqualStrings(source, try ctx.read(archive));

    const bounds_requests =
        \\{"type":"get_fork_messages","entryFormat":"visible","forkView":"targets","id":"bounded-targets"}
        \\{"type":"get_fork_messages","entryFormat":"visible","forkView":"targets","forkTargetPage":{"limit":1},"id":"bounded-page"}
        \\
    ;
    for ([_]usize{ 256, 257 }) |count| {
        const file = try std.fmt.allocPrint(ctx.a, "owned-fork-target-charge-{d}.jsonl", .{count});
        var seed = std.Io.Writer.Allocating.init(ctx.a);
        defer seed.deinit();
        try seed.writer.writeAll("{\"type\":\"session\",\"version\":3,\"id\":\"owned-fork-target-charge\",\"cwd\":\".\"}\n");
        for (0..count) |i| {
            try seed.writer.print("{{\"type\":\"message\",\"id\":\"media-{d}\",\"parentId\":", .{i + 1});
            if (i == 0) try seed.writer.writeAll("null") else try seed.writer.print("\"media-{d}\"", .{i});
            try seed.writer.writeAll(",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"not read\"}]}}\n");
        }
        try ctx.write(file, seed.written());
        const responses = try ctx.rpc(bounds_requests, &.{ "--session", file, "--no-session", "--no-tools", "--no-mcp" });
        try std.testing.expectEqual(@as(usize, 2), responses.len);
        for (responses) |response| {
            if (count == 256) {
                try std.testing.expect(try Case.truth(response, "success"));
                try ctx.expectJson("{\"targets\":[]}", try Case.data(response));
            } else {
                try std.testing.expect(!try Case.truth(response, "success"));
                try std.testing.expectEqualStrings("VisibleForkProjectionTooLarge", try Case.text(response, "error"));
                try std.testing.expect(!response.object.contains("data"));
            }
        }
        try std.testing.expectEqualStrings(seed.written(), try ctx.read(file));
    }
    try std.testing.expectEqual(@as(usize, 0), (try ctx.sessionFiles()).len);
}

fn explicitTreeForkQualification(ctx: *Case) !void {
    const Endpoint = @import("loopback.zig");
    const source_path = "owned-pi-fork-branches.jsonl";
    const converted_path = "owned-converted-fork-branches.jsonl";
    const source =
        \\{"type":"session","version":3,"id":"owned-pi-fork-branches","cwd":"."}
        \\{"type":"message","id":"root","parentId":null,"message":{"role":"user","content":"fictional common root"}}
        \\{"type":"message","id":"left-first","parentId":"root","message":{"role":"user","content":"fictional left first"}}
        \\{"type":"message","id":"left-answer","parentId":"left-first","message":{"role":"assistant","stopReason":"stop","content":"fictional assistant only"}}
        \\{"type":"model_change","id":"left-meta","parentId":"left-answer","modelId":"fictional-model-metadata"}
        \\{"type":"message","id":"right-first","parentId":"root","message":{"role":"user","content":[{"type":"text","text":"fictional right "},{"type":"text","text":"first"}]}}
        \\{"type":"message","id":"left-late","parentId":"left-meta","message":{"role":"user","content":"fictional left late"}}
        \\{"type":"custom_message","id":"hidden","parentId":"right-first","customType":"fixture-hidden","display":false,"content":"fictional hidden custom record"}
        \\{"type":"message","id":"right-last","parentId":"hidden","message":{"role":"user","content":[{"type":"text","text":"fictional right "},{"type":"text","text":"last"}]}}
        \\
    ;
    const selected =
        \\{"messages":[{"entryId":"root","text":"fictional common root"},{"entryId":"right-first","text":"fictional right first"},{"entryId":"right-last","text":"fictional right last"}]}
    ;
    const all_held =
        \\{"messages":[{"entryId":"root","text":"fictional common root"},{"entryId":"left-first","text":"fictional left first"},{"entryId":"right-first","text":"fictional right first"},{"entryId":"left-late","text":"fictional left late"},{"entryId":"right-last","text":"fictional right last"}]}
    ;
    const Fixture = struct {
        fn inspect(case_ctx: *Case, endpoint: []const u8, source_name: []const u8, active_text: []const u8, stored_text: []const u8, held_ids: []const []const u8) !void {
            const requests =
                \\{"type":"get_entries","id":"before"}
                \\{"type":"get_fork_messages","id":"native"}
                \\{"type":"get_fork_messages","id":"active","entryFormat":"visible"}
                \\{"type":"get_fork_messages","id":"stored","entryFormat":"visible","forkView":"visible-stored"}
                \\{"type":"get_entries","id":"after"}
                \\
            ;
            // Real read-only RPC using the existing numeric-loopback tripwire;
            // there are no prompt, tool, fork, or selection-change requests.
            const result = try case_ctx.pi(&.{ "--mode", "rpc", "--session", source_name, "--no-session", "--no-tools", "--no-mcp", "--provider", "openai", "--base-url", endpoint, "--api-key", "dummy" }, .{ .input = requests, .mock = false });
            try std.testing.expectEqualStrings("", result.stderr);
            const frames = try case_ctx.jsonLines(result.stdout);
            try std.testing.expect(frames.len == 5);
            for (frames, [_][]const u8{ "before", "native", "active", "stored", "after" }, [_][]const u8{ "get_entries", "get_fork_messages", "get_fork_messages", "get_fork_messages", "get_entries" }) |frame, request_id, command| {
                try std.testing.expect(try Case.truth(frame, "success"));
                try std.testing.expectEqualStrings(request_id, try Case.text(frame, "id"));
                try std.testing.expectEqualStrings(command, try Case.text(frame, "command"));
            }
            const before = try Case.data(frames[0]);
            try std.testing.expectEqualStrings("right-last", try Case.text(before, "leafId"));
            try std.testing.expectEqual(held_ids.len, try Case.count(before, "entries"));
            const rows = try Case.field(before, "entries");
            for (held_ids, 0..) |entry_id, index| try std.testing.expectEqualStrings(entry_id, try Case.text(try Case.at(rows, index), "id"));
            try case_ctx.expectJson(stored_text, try Case.data(frames[1]));
            try case_ctx.expectJson(active_text, try Case.data(frames[2]));
            try case_ctx.expectJson(stored_text, try Case.data(frames[3]));
            try std.testing.expect(Case.jsonEqual(before, try Case.data(frames[4])));
        }
    };
    try ctx.write(source_path, source);
    try std.testing.expect(!(try ctx.exists(converted_path)));
    var provider: Endpoint = undefined;
    const endpoint = try provider.create(ctx, &.{});
    defer provider.destroy();

    // Ordinary foreign load owns only the selected ancestry. Even an
    // explicit stored view must not silently open the two inactive rows.
    try Fixture.inspect(ctx, endpoint, source_path, selected, selected, &.{ "root", "right-first", "hidden", "right-last" });
    try std.testing.expectEqualStrings(source, try ctx.read(source_path));
    try std.testing.expect(!(try ctx.exists(converted_path)));

    // The separate explicitly requested offline operation publishes an
    // exclusive native copy, without rewriting the Pi source.
    const conversion_args: []const []const u8 = &.{ "--convert-tree", source_path, converted_path, "--offline", "--provider", "openai", "--base-url", endpoint, "--api-key", "dummy" };
    const conversion = try ctx.pi(conversion_args, .{ .mock = false });
    try Case.contains(conversion.stdout, "Converted all supported message branches to native JSONL.");
    try std.testing.expectEqualStrings(source, try ctx.read(source_path));
    const converted_bytes = try ctx.read(converted_path);
    const converted_rows = try ctx.jsonLines(converted_bytes);
    try std.testing.expect(converted_rows.len == 8);
    try std.testing.expectEqualStrings("header", try Case.text(converted_rows[0], "type"));
    try std.testing.expectEqualStrings("right-last", try Case.text(converted_rows[0], "tipId"));
    const physical_ids = [_][]const u8{ "root", "left-first", "left-answer", "right-first", "left-late", "hidden", "right-last" };
    for (converted_rows[1..], physical_ids) |row, entry_id| try std.testing.expectEqualStrings(entry_id, try Case.text(row, "id"));

    // Only now do the ordinary native and explicit visible-stored views
    // enumerate both loaded branches in their original physical order.
    try Fixture.inspect(ctx, endpoint, converted_path, selected, all_held, &physical_ids);
    try std.testing.expectEqualStrings(converted_bytes, try ctx.read(converted_path));
    try std.testing.expectEqualStrings(source, try ctx.read(source_path));

    const refused = try ctx.pi(conversion_args, .{ .mock = false, .success = false });
    try std.testing.expect(refused.term == .exited and refused.term.exited == 1);
    try std.testing.expectEqualStrings("", refused.stdout);
    try Case.contains(refused.stderr, "pi:");
    try std.testing.expectEqualStrings(converted_bytes, try ctx.read(converted_path));
    try std.testing.expectEqualStrings(source, try ctx.read(source_path));
    try std.testing.expect((try provider.finish()).len == 0);
    try std.testing.expect((try ctx.sessionFiles()).len == 0);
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
