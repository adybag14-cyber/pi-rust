//! Negative and affirmative tree conversion checks with no live provider.
const std = @import("std");
const Case = @import("case.zig");

pub const cases = .{
    .{ "test_explicit_message_tree_conversion_preserves_forks_selection_and_global_metadata", roundTrip },
    .{ "test_tree_conversion_collapses_only_inert_parent_links_and_never_runs_imported_actions", inert },
    .{ "test_native_session_leaf_creates_a_derived_branch_not_an_inplace_overwrite", derived },
    .{ "test_branch_listing_supports_legacy_ids_and_rejects_ambiguous_input", legacy },
    .{ "test_native_empty_root_never_reactivates_an_inactive_sibling", emptyRoot },
    .{ "test_branch_topology_all_nodes_multiple_roots_internal_tip_and_private_payloads", topology },
    .{ "test_branch_topology_legacy_archive_and_structural_validation", structure },
    .{ "test_migrate_session_private_validation_and_copy_preserve_source_and_v3", migrationCopy },
    .{ "test_migrate_session_declines_invalid_existing_and_mixed_requests", migrationRefusals },
    .{ "test_migrate_session_accepts_documented_retain_none_boundary", migrationRetainNone },
};

const legacy_archive =
    \\{"type":"session","version":2,"id":"source-private-id","cwd":"/not-opened","future":9007199254740993}
    \\{"type":"message","id":"a","parentId":null,"message":{"role":"user","content":"private-fixture-root"}}
    \\{"type":"message","id":"old","parentId":"a","message":{"role":"assistant","content":"old-sibling"}}
    \\{"type":"message","id":"current","parentId":"a","message":{"role":"assistant","content":"new-sibling"}}
    \\
;

fn migrationCopy(ctx: *Case) !void {
    const v1 = "{\"type\":\"session\",\"id\":\"legacy\",\"cwd\":\"/untouched\"}\n" ++
        "{\"type\":\"message\",\"message\":{\"role\":\"user\",\"content\":\"old text\"}}\n";
    try ctx.write("v1.jsonl", v1);
    const old = try ctx.pi(&.{ "--migrate-session", "v1.jsonl", "--write", "from-v1.jsonl" }, .{ .mock = false });
    try Case.contains(old.stdout, "Pi session v1 -> v3: 1 entry; wrote new copy");
    try std.testing.expectEqual(@as(i64, 3), try Case.number((try rows(ctx, "from-v1.jsonl"))[0], "version"));
    try std.testing.expectEqualStrings(v1, try ctx.read("v1.jsonl"));

    try ctx.write("legacy-private.jsonl", legacy_archive);
    const summary = try ctx.pi(&.{ "--migrate-session", "legacy-private.jsonl" }, .{ .mock = false, .input = "private-stdin-fixture\n" });
    try Case.contains(summary.stdout, "Pi session v2 -> v3: 3 entries; validated");
    for ([_][]const u8{ "source-private-id", "private-fixture-root", "private-stdin-fixture", "legacy-private.jsonl" }) |piece| {
        try Case.absent(summary.stdout, piece);
        try Case.absent(summary.stderr, piece);
    }
    try std.testing.expect(!(try ctx.exists("migrated.jsonl")));
    try std.testing.expectEqualStrings(legacy_archive, try ctx.read("legacy-private.jsonl"));

    const copy = try ctx.pi(&.{ "--migrate-session", "legacy-private.jsonl", "--write", "migrated.jsonl" }, .{ .mock = false });
    try Case.contains(copy.stdout, "wrote new copy");
    try Case.absent(copy.stdout, "migrated.jsonl");
    const bytes = try ctx.read("migrated.jsonl");
    try Case.contains(bytes, "9007199254740993");
    const migrated = try rows(ctx, "migrated.jsonl");
    try std.testing.expectEqual(@as(usize, 4), migrated.len);
    try std.testing.expectEqual(@as(i64, 3), try Case.number(migrated[0], "version"));
    try std.testing.expectEqualStrings("old", try Case.text(migrated[2], "id"));
    try std.testing.expectEqualStrings("current", try Case.text(migrated[3], "id"));
    for (migrated[2..]) |branch| try std.testing.expectEqualStrings("a", try Case.text(branch, "parentId"));
    _ = try ctx.pi(&.{ "--migrate-session", "migrated.jsonl", "--write", "v3-copy.jsonl" }, .{ .mock = false });
    try std.testing.expectEqualStrings(bytes, try ctx.read("v3-copy.jsonl"));
    try std.testing.expectEqualStrings(legacy_archive, try ctx.read("legacy-private.jsonl"));
}

fn migrationRetainNone(ctx: *Case) !void {
    try ctx.env.put("PI_OFFLINE", "1");
    const input =
        \\{"type":"session","version":2,"id":"retain-none","cwd":"."}
        \\{"type":"message","id":"prior","parentId":null,"message":{"role":"user","content":"private-prior-fixture"}}
        \\{"type":"compaction","id":"cut","parentId":"prior","firstKeptEntryId":"cut","summary":"local checkpoint"}
        \\{"type":"message","id":"after","parentId":"cut","message":{"role":"assistant","content":"next answer"}}
    ;
    try ctx.write("retained-none.jsonl", input);
    const copied = try ctx.pi(&.{ "--migrate-session", "retained-none.jsonl", "--write", "copy.jsonl" }, .{ .mock = false });
    try Case.expectLine(copied.stdout, "Pi session v2 -> v3: 3 entries; wrote new copy");
    try Case.absent(copied.stdout, "private-prior-fixture");
    try Case.absent(copied.stderr, "private-prior-fixture");
    try std.testing.expectEqualStrings(input, try ctx.read("retained-none.jsonl"));
    const migrated = try rows(ctx, "copy.jsonl");
    try std.testing.expectEqual(@as(usize, 4), migrated.len);
    try std.testing.expectEqualStrings("cut", try Case.text(migrated[2], "firstKeptEntryId"));
    try Case.contains(try ctx.read("copy.jsonl"), "private-prior-fixture");
    const visible = try ctx.pi(&.{ "--view-session", "copy.jsonl" }, .{ .mock = false });
    try Case.contains(try ctx.read("copy.jsonl"), "local checkpoint");
    try Case.contains(visible.stdout, "[summary omitted]");
    try Case.absent(visible.stdout, "local checkpoint");
    try Case.contains(visible.stdout, "next answer");
    try Case.absent(visible.stdout, "private-prior-fixture");
}

fn migrationRefusals(ctx: *Case) !void {
    try ctx.write("source.jsonl", legacy_archive);
    try ctx.write("broken.jsonl", "{broken\n");
    try ctx.write("existing.jsonl", "preserve me");
    const rejects = [_][]const []const u8{
        &.{"--migrate-session"},
        &.{ "--mode", "rpc", "--migrate-session", "source.jsonl" },
        &.{ "--migrate-session", "source.jsonl", "--mode", "rpc" },
        &.{ "--migrate-session", ".", "--write", "directory-copy.jsonl" },
        &.{ "--migrate-session", "source.jsonl", "--write", "not-jsonl.txt" },
        &.{ "--migrate-session", "source.jsonl", "--write", "source.jsonl" },
        &.{ "--migrate-session", "source.jsonl", "--write", "existing.jsonl" },
        &.{ "--migrate-session", "broken.jsonl", "--write", "never.jsonl" },
    };
    for (rejects) |args| {
        const bad = try ctx.pi(args, .{ .mock = false, .success = false });
        try std.testing.expect(bad.term == .exited and bad.term.exited == 1);
        try Case.contains(bad.stderr, "pi: ");
        try std.testing.expectEqualStrings("", bad.stdout);
        try Case.absent(bad.stderr, "private-fixture-root");
    }
    if (comptime @import("builtin").os.tag != .windows) {
        try ctx.dir.symLink(ctx.io, "source.jsonl", "source-link.jsonl", .{});
        const link = try ctx.pi(&.{ "--migrate-session", "source-link.jsonl", "--write", "link-copy.jsonl" }, .{ .mock = false, .success = false });
        try std.testing.expect(link.term == .exited and link.term.exited == 1);
        try Case.contains(link.stderr, "ExpectedMigrationFile");
        try std.testing.expect(!(try ctx.exists("link-copy.jsonl")));
    }
    try std.testing.expectEqualStrings(legacy_archive, try ctx.read("source.jsonl"));
    try std.testing.expectEqualStrings("preserve me", try ctx.read("existing.jsonl"));
    for ([_][]const u8{ "never.jsonl", "directory-copy.jsonl", "not-jsonl.txt" }) |path| {
        try std.testing.expect(!(try ctx.exists(path)));
    }
}

fn rows(ctx: *Case, file: []const u8) ![]const Case.Json {
    return ctx.jsonLines(try ctx.read(file));
}

fn ids(ctx: *Case, values: []const Case.Json, property: []const u8) ![]const []const u8 {
    const out = try ctx.a.alloc([]const u8, values.len);
    for (values, out) |value, *slot| slot.* = try Case.text(value, property);
    return out;
}

fn roundTrip(ctx: *Case) !void {
    _ = try ctx.pi(&.{ "-i", "--no-tools", "--session", "source.jsonl", "--name", "review" }, .{
        .input = "root\n/label m2 shared\nold\n/label m4 previous\n/tree m2\nnew\n/tree m4\n/quit\n",
    });
    const before = try ctx.read("source.jsonl");
    _ = try ctx.pi(&.{ "--convert-tree", "source.jsonl", "all.jsonl" }, .{ .mock = false });
    const all = try rows(ctx, "all.jsonl");
    try std.testing.expectEqual(@as(i64, 3), try Case.number(all[0], "version"));
    try std.testing.expectEqualStrings("session_info", try Case.text(all[all.len - 1], "type"));
    try std.testing.expectEqualStrings("review", try Case.text(all[all.len - 1], "name"));
    const messages = try ctx.pick(all, "type", "message");
    try std.testing.expectEqual(@as(usize, 6), messages.len);
    for ([_][]const u8{ "m3", "m5" }) |id| {
        const record = try ctx.pick(messages, "id", id);
        try std.testing.expectEqual(@as(usize, 1), record.len);
        try std.testing.expectEqualStrings("m2", try Case.text(record[0], "parentId"));
    }
    const labels = try ctx.pick(all, "type", "label");
    try std.testing.expectEqual(@as(usize, 2), labels.len);
    for ([_][]const u8{ "previous", "shared" }) |name|
        try std.testing.expectEqual(@as(usize, 1), (try ctx.pick(labels, "label", name)).len);
    _ = try ctx.pi(&.{ "--export-jsonl", "all.jsonl", "active.jsonl" }, .{ .mock = false });
    try Case.expectStringList(&.{ "m1", "m2", "m3", "m4" }, try ids(ctx, try ctx.pick(try rows(ctx, "active.jsonl"), "type", "message"), "id"));
    _ = try ctx.pi(&.{ "--export-jsonl", "all.jsonl", "--session-leaf", "m6", "sibling.jsonl" }, .{ .mock = false });
    const sibling = try rows(ctx, "sibling.jsonl");
    try Case.expectStringList(&.{ "m1", "m2", "m5", "m6" }, try ids(ctx, try ctx.pick(sibling, "type", "message"), "id"));
    try Case.expectStringList(&.{"shared"}, try ids(ctx, try ctx.pick(sibling, "type", "label"), "label"));
    try std.testing.expectEqualStrings("review", try Case.text(sibling[sibling.len - 1], "name"));
    _ = try ctx.pi(&.{ "--convert-tree", "all.jsonl", "restored.jsonl" }, .{ .mock = false });
    const restored = try rows(ctx, "restored.jsonl");
    try std.testing.expectEqualStrings("m4", try Case.text(restored[0], "tipId"));
    try Case.expectStringList(try ids(ctx, messages, "id"), try ids(ctx, restored[1..], "id"));
    try std.testing.expectEqualStrings("previous", try Case.text(restored[4], "piZigLabel"));
    try std.testing.expectEqualStrings("m2", try Case.text(restored[5], "parentId"));
    for ([_][]const []const u8{
        &.{ "--convert-tree", "all.jsonl", "source.jsonl" },
        &.{ "--convert-tree", "source.jsonl", "all.jsonl" },
        &.{ "--convert-tree", "all.jsonl", "--session-leaf", "m4", "invalid.jsonl" },
        &.{ "--convert-tree", "all.jsonl", "--export-jsonl", "all.jsonl", "invalid.jsonl" },
    }) |args| _ = try ctx.pi(args, .{ .mock = false, .success = false });
    try std.testing.expect(!(try ctx.exists("invalid.jsonl")));
    try std.testing.expectEqualStrings(before, try ctx.read("source.jsonl"));
    const after = try rows(ctx, "all.jsonl");
    try std.testing.expectEqual(all.len, after.len);
    for (all, after) |a, b| try std.testing.expect(Case.jsonEqual(a, b));
}

fn inert(ctx: *Case) !void {
    const original =
        \\{"type":"session","version":3,"id":"example","cwd":"/archive"}
        \\{"type":"message","id":"a","parentId":null,"message":{"role":"user","content":"branch one"}}
        \\{"type":"model_change","id":"meta","parentId":"a","modelId":"ignore"}
        \\{"type":"message","id":"b","parentId":null,"message":{"role":"user","content":"branch two"}}
        \\{"type":"message","id":"bad","parentId":"meta","message":{"role":"assistant","stopReason":"aborted","content":"skip-failed"}}
        \\{"type":"message","id":"c","parentId":"bad","message":{"role":"assistant","content":[{"type":"thinking","thinking":"private-reasoning"},{"type":"toolCall","id":"prior","name":"write","arguments":{"path":"never","content":"x"}}]}}
        \\{"type":"custom","id":"ext","parentId":"b","data":"do-not-interpret"}
        \\
    ;
    try ctx.write("external.jsonl", original);
    _ = try ctx.pi(&.{ "--convert-tree", "external.jsonl", "tree.jsonl" }, .{ .mock = false });
    const tree = try rows(ctx, "tree.jsonl");
    try std.testing.expectEqualStrings("b", try Case.text(tree[0], "tipId"));
    try Case.expectStringList(&.{ "a", "b", "c" }, try ids(ctx, tree[1..], "id"));
    try std.testing.expect((tree[2].object.get("parentId") orelse .null) == .null);
    try std.testing.expectEqualStrings("a", try Case.text(tree[3], "parentId"));
    const bytes = try ctx.read("tree.jsonl");
    try Case.contains(bytes, "prior");
    for ([_][]const u8{ "private-reasoning", "do-not-interpret", "skip-failed" }) |hidden| try Case.absent(bytes, hidden);
    try std.testing.expect(!(try ctx.exists("never")));
    for ([_][]const u8{ "compaction", "context_edit", "branch_summary" }) |kind| {
        try ctx.write("external.jsonl", try std.fmt.allocPrint(ctx.a, "{s}{{\"type\":\"{s}\",\"id\":\"end\",\"parentId\":\"a\"}}", .{ original, kind }));
        const deny = try ctx.pi(&.{ "--convert-tree", "external.jsonl", "blocked.jsonl" }, .{ .mock = false, .success = false });
        try Case.contains(deny.stderr, "TreeRequiresProjection");
        try std.testing.expect(!(try ctx.exists("blocked.jsonl")));
    }
    try ctx.write("external.jsonl", original ++ "{\"type\":\"custom\",\"id\":\"empty\",\"parentId\":null}");
    const stopped = try ctx.pi(&.{ "--convert-tree", "external.jsonl", "blocked.jsonl" }, .{ .mock = false, .success = false });
    try Case.contains(stopped.stderr, "NoActiveMessage");
    try std.testing.expect(!(try ctx.exists("blocked.jsonl")));
}

fn derived(ctx: *Case) !void {
    _ = try ctx.pi(&.{ "--session", "native.jsonl", "-i" }, .{ .input = "parent\nleft\n/tree m2\nright\n/quit\n" });
    const original = try ctx.read("native.jsonl");
    const listing = try ctx.pi(&.{ "--list-branches", "native.jsonl" }, .{ .mock = false });
    try Case.contains(listing.stdout, "  m4");
    try Case.contains(listing.stdout, "* m6");
    _ = try ctx.pi(&.{ "--session", try ctx.path("native.jsonl"), "--session-leaf", "m4", "-p", "after selection" }, .{});
    const files = try ctx.sessionFiles();
    try std.testing.expectEqual(@as(usize, 1), files.len);
    const branch = try ctx.read(files[0]);
    try Case.contains(branch, "left");
    try Case.absent(branch, "right");
    try Case.contains(branch, "after selection");
    try std.testing.expectEqualStrings(original, try ctx.read("native.jsonl"));
    _ = try ctx.pi(&.{ "--session", "absent.jsonl", "--session-leaf", "m1", "-p", "skip" }, .{ .success = false });
    try std.testing.expect(!(try ctx.exists("absent.jsonl")));
}

fn legacy(ctx: *Case) !void {
    try ctx.write("legacy.jsonl",
        \\{"type":"session","id":"a","cwd":"."}
        \\{"type":"message","message":{"role":"user","content":"secret"}}
        \\
    );
    const ok = try ctx.pi(&.{ "--list-branches", "legacy.jsonl" }, .{ .mock = false });
    try std.testing.expectEqualStrings("* legacy-1", std.mem.trim(u8, ok.stdout, " \t\r\n"));
    try ctx.write("legacy.jsonl",
        \\{"type":"session","id":"a","cwd":".","version":3}
        \\{"type":"message","id":"x","parentId":"x"}
        \\
    );
    _ = try ctx.pi(&.{ "--list-branches", "legacy.jsonl" }, .{ .mock = false, .success = false });
    _ = try ctx.pi(&.{ "--session-leaf", "x", "-p", "skip" }, .{ .success = false });
    _ = try ctx.pi(&.{ "--list-branches", "legacy.jsonl", "--mode", "rpc" }, .{ .success = false });
}

fn saveEmptyRoot(ctx: *Case, tip_raw: []const u8) !void {
    const head_path = try std.json.Stringify.valueAlloc(ctx.a, ctx.root, .{});
    const data = try std.fmt.allocPrint(ctx.a,
        \\{{"type":"header","id":"tree","cwd":{s},"tipId":{s}}}
        \\{{"type":"message","id":"m1","parentId":null,"role":"user","content":"abandoned"}}
        \\{{"type":"message","id":"m2","parentId":"m1","role":"assistant","content":"private answer"}}
    , .{ head_path, tip_raw });
    try ctx.write("root-position.jsonl", data);
}

fn emptyRoot(ctx: *Case) !void {
    for ([_][]const u8{ "false", "{}", "[]", "\"\"", "{\"emptyRoot\":false}", "{\"emptyRoot\":1}", "{\"emptyRoot\":true,\"other\":true}" }) |invalid| {
        try saveEmptyRoot(ctx, invalid);
        _ = try ctx.pi(&.{ "--list-branches", "root-position.jsonl", "--tree" }, .{ .mock = false, .success = false });
        _ = try ctx.pi(&.{ "--view-session", "root-position.jsonl" }, .{ .mock = false, .success = false });
    }
    try saveEmptyRoot(ctx, "{\"emptyRoot\":true}");
    const original = try ctx.read("root-position.jsonl");
    for ([_]bool{ false, true }) |tree| {
        const args: []const []const u8 = if (tree) &.{ "--mode", "json", "--list-branches", "root-position.jsonl", "--tree" } else &.{ "--mode", "json", "--list-branches", "root-position.jsonl" };
        const out = try ctx.pi(args, .{ .mock = false });
        try Case.absent(out.stdout, "abandoned");
        const entries = try ctx.jsonLines(out.stdout);
        try Case.expectStringList(if (tree) &.{ "m1", "m2" } else &.{"m2"}, try ids(ctx, entries, "entryId"));
        for (entries) |entry| {
            try std.testing.expect(!(try Case.truth(entry, "active")));
            if (entry.object.get("onActivePath")) |in_path| try std.testing.expect(in_path == .bool and !in_path.bool);
        }
    }
    const empty = try ctx.pi(&.{ "--view-session", "root-position.jsonl" }, .{ .mock = false });
    try Case.absent(empty.stdout, "abandoned");
    try Case.absent(empty.stdout, "private answer");
    const chosen = try ctx.pi(&.{ "--view-session", "root-position.jsonl", "--session-leaf", "m2" }, .{ .mock = false });
    try Case.contains(chosen.stdout, "private answer");
    try std.testing.expectEqualStrings(original, try ctx.read("root-position.jsonl"));
}

fn countLines(text: []const u8) usize {
    if (text.len == 0) return 0;
    const newlines = std.mem.count(u8, text, "\n");
    return newlines + @intFromBool(text[text.len - 1] != '\n');
}

fn topology(ctx: *Case) !void {
    const special = "id\"\n\t* forged\x1b[2J\x7f\u{0085}\u{202e}😀";
    const Node = struct { name: []const u8, parent: ?[]const u8, depth: usize };
    const nodes = [_]Node{
        .{ .name = "root", .parent = null, .depth = 0 },
        .{ .name = "a", .parent = "root", .depth = 1 },
        .{ .name = "other", .parent = null, .depth = 0 },
        .{ .name = "a2", .parent = "a", .depth = 2 },
        .{ .name = "sibling", .parent = "root", .depth = 1 },
        .{ .name = special, .parent = "a", .depth = 2 },
        .{ .name = "tail", .parent = "other", .depth = 1 },
    };
    var buf = std.Io.Writer.Allocating.init(ctx.a);
    defer buf.deinit();
    try buf.writer.writeAll("{\"type\":\"header\",\"id\":\"private-id\",\"tipId\":\"a\",\"cwd\":\"private-path\"}\r\n");
    for (nodes) |node| {
        try buf.writer.writeAll(try std.json.Stringify.valueAlloc(ctx.a, .{
            .type = "message",
            .id = node.name,
            .parentId = node.parent,
            .role = "user",
            .content = "private-turn",
            .piZigLabel = "private-label",
        }, .{ .escape_unicode = true }));
        try buf.writer.writeAll("\r\n");
    }
    const original = buf.written();
    try ctx.write("tree.jsonl", original);
    const out = try ctx.pi(&.{ "--list-branches", "tree.jsonl", "--tree", "--mode", "json" }, .{ .mock = false });
    for ([_][]const u8{ "private", "\x1b", "\u{202e}" }) |secret| try Case.absent(out.stdout, secret);
    const actual = try ctx.jsonLines(out.stdout);
    try std.testing.expectEqual(nodes.len, actual.len);
    for (nodes, actual) |expected, row| {
        var kids: usize = 0;
        for (nodes) |child| {
            if (child.parent) |parent| if (Case.eql(parent, expected.name)) {
                kids += 1;
            };
        }
        const active = Case.eql(expected.name, "a");
        const data = try std.json.Stringify.valueAlloc(ctx.a, .{
            .entryId = expected.name,
            .parentId = expected.parent,
            .depth = expected.depth,
            .childCount = kids,
            .active = active,
            .leaf = kids == 0,
            .onActivePath = active or Case.eql(expected.name, "root"),
        }, .{});
        try ctx.expectJson(data, row);
    }
    const plain = (try ctx.pi(&.{ "--tree", "--list-branches", "tree.jsonl" }, .{ .mock = false })).stdout;
    try Case.contains(plain, ". \"root\" parent=null depth=0 children=2");
    try Case.contains(plain, "* \"a\" parent=\"root\" depth=1 children=2");
    try std.testing.expectEqual(@as(usize, 7), countLines(plain));
    const short = (try ctx.pi(&.{ "--list-branches", "tree.jsonl" }, .{ .mock = false })).stdout;
    try std.testing.expectEqual(@as(usize, 5), countLines(short));
    for ([_][]const u8{ plain, short }) |text| {
        for ([_][]const u8{ "private", "\x1b", "\x7f", "\u{202e}", "\n* forged" }) |hidden| try Case.absent(text, hidden);
    }
    try std.testing.expectEqualStrings(original, try ctx.read("tree.jsonl"));
    _ = try ctx.pi(&.{"--tree"}, .{ .mock = false, .success = false });
    for ([_][]const []const u8{
        &.{ "--session-leaf", "a" }, &.{ "--session", "tree.jsonl" },                &.{ "--mode", "rpc" },
        &.{"--list-models"},         &.{ "--view-session", "tree.jsonl" },           &.{ "--session-stats", "tree.jsonl" },
        &.{"-p"},                    &.{ "--mode", "json", "--event-format", "pi" },
    }) |extra| {
        const args = try std.mem.concat(ctx.a, []const u8, &.{ &.{ "--list-branches", "tree.jsonl", "--tree" }, extra });
        _ = try ctx.pi(args, .{ .mock = false, .success = false });
    }
    try std.testing.expectEqualStrings(original, try ctx.read("tree.jsonl"));
}

fn load(ctx: *Case, contents: []const u8, success: bool) ![]const u8 {
    try ctx.write("tree.jsonl", contents);
    return (try ctx.pi(&.{ "--list-branches", "tree.jsonl", "--tree", "--mode", "json" }, .{ .mock = false, .success = success })).stdout;
}

fn structure(ctx: *Case) !void {
    const bare = "{\"type\":\"session\",\"id\":\"header\"}\n";
    const message = "{\"type\":\"message\",\"message\":{\"role\":\"assistant\",\"content\":\"private\"}}\n";
    try std.testing.expectEqualStrings("", try load(ctx, bare, true));
    const old = try ctx.jsonLines(try load(ctx, bare ++ message ++ message ++ message, true));
    try Case.expectStringList(&.{ "legacy-1", "legacy-2", "legacy-3" }, try ids(ctx, old, "entryId"));
    try std.testing.expect((try Case.field(old[0], "parentId")) == .null);
    try std.testing.expectEqualStrings("legacy-1", try Case.text(old[1], "parentId"));
    try std.testing.expectEqualStrings("legacy-2", try Case.text(old[2], "parentId"));
    for (old) |entry| try std.testing.expect(try Case.truth(entry, "onActivePath"));
    const pi = "{\"type\":\"session\",\"id\":\"header\",\"version\":3}\n";
    const root = "{\"type\":\"message\",\"id\":\"r\",\"parentId\":null,\"message\":{\"role\":\"assistant\",\"content\":\"private\"}}\n";
    const out = try load(ctx, pi ++ root ++ "{\"type\":\"label\",\"id\":\"a\",\"parentId\":\"r\",\"label\":\"private-label\"}\n" ++
        "{\"type\":\"compaction\",\"id\":\"b\",\"parentId\":\"r\",\"summary\":\"private-summary\"}", true);
    try Case.absent(out, "private");
    const nodes = try ctx.jsonLines(out);
    try std.testing.expectEqual(@as(usize, 3), nodes.len);
    for (nodes, [_]bool{ true, false, true }, [_]bool{ false, false, true }) |node, in_path, selected| {
        try std.testing.expectEqual(in_path, try Case.truth(node, "onActivePath"));
        try std.testing.expectEqual(selected, try Case.truth(node, "active"));
    }
    for ([_][]const u8{
        root,                                                           "{\"type\":\"message\",\"id\":\"x\"}", "{\"type\":\"message\",\"id\":\"x\",\"parentId\":\"x\"}",
        "{\"type\":\"message\",\"id\":\"x\",\"parentId\":\"unknown\"}", pi,                                    "{\"type\":\"message\",\"id\":3}",
    }) |bad| try std.testing.expectEqualStrings("", try load(ctx, try std.mem.concat(ctx.a, u8, &.{ pi, root, bad }), false));
    try std.testing.expectEqualStrings("", try load(ctx, "{\"type\":\"header\",\"id\":\"h\",\"tipId\":\"missing\"}\n" ++ root, false));
}
