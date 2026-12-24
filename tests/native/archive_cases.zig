//! Executable archive compatibility and no-clobber regression cases.
const std = @import("std");
const Case = @import("case.zig");
const Io = std.Io;
const Json = Case.Json;
const expect = std.testing.expect;
const eql = std.testing.expectEqualStrings;
const num = Case.number;
const text = Case.text;
const field = Case.field;
const at = Case.at;
const ok = Case.truth;
const has = Case.contains;
const not = Case.absent;

pub const cases = .{
    .{ "test_pi_projection_missing_content_null_edits_and_compaction_positions", projection },
    .{ "test_pi_row_ids_timestamps_and_cursors_survive_edits_archive_and_append", cursors },
    .{ "test_read_only_legacy_pi_session_migrations", legacy },
    .{ "test_explicit_archive_migration_validates_references_before_publishing", migrateReferences },
    .{ "test_archive_migration_report_only_accepts_one_leading_utf8_marker", migrationArchiveMarker },
    .{ "test_archive_migration_json_reports_only_validated_version_and_count", migrationJsonValidation },
    .{ "test_explicit_in_place_legacy_migration_retains_verified_backup", migrationInPlace },
    .{ "test_in_place_legacy_migration_refuses_stale_bad_or_occupied_paths", migrationInPlaceRefusals },
    .{ "test_in_place_legacy_migration_refuses_both_actual_hardlink_names", migrationInPlaceHardlinks },
    .{ "test_direct_named_leaf_jsonl_export_uses_selected_failure_status_without_changing_other_routes", directNamedLeafFailureStatus },
    .{ "test_selected_pi_archive_export_preserves_legacy_assistant_failure", namedLegacyAssistantFailure },
    .{ "test_pi_v3_export_offline_round_trip_tools_and_unknown_usage", roundtrip },
    .{ "test_importing_context_edits_and_compaction_keeps_accounting_but_resets_measurements", barrierUsage },
    .{ "test_native_model_usage_matches_repl_and_rpc_after_compaction", compactedUsage },
    .{ "test_session_limit_is_inclusive_on_read_and_rejects_one_extra_byte", inclusiveLimit },
};

fn projection(ctx: *Case) !void {
    const prefix =
        \\{"type":"session","version":3,"id":"pi","cwd":"/archive"}
        \\{"type":"message","id":"a","parentId":null,"message":{"role":"user"}}
        \\{"type":"message","id":"b","parentId":"a","message":{"role":"assistant","content":null}}
        \\{"type":"branch_summary","id":"c","parentId":"b","summary":"hidden branch"}
        \\{"type":"compaction","id":"d","parentId":"c","summary":"hidden checkpoint","firstKeptEntryId":"a"}
        \\{"type":"message","id":"e","parentId":"d","message":{"role":"bashExecution","output":"hidden shell"}}
        \\{"type":"context_edit","id":"f","parentId":"e","targetId":"c","replacement":null}
        \\{"type":"context_edit","id":"g","parentId":"f","targetId":"d","replacement":null}
        \\{"type":"context_edit","id":"h","parentId":"g","targetId":"e","replacement":null}
        \\{"type":"branch_summary","id":"i","parentId":"h","summary":""}
        \\
    ;
    const end = "{\"type\":\"context_edit\",\"id\":\"j\",\"parentId\":\"i\",\"targetId\":\"a\",\"replacement\":";
    const source = prefix ++ end ++ "{\"content\":\"restored\"}}";
    try ctx.write("projection.jsonl", source);
    _ = try ctx.pi(&.{ "--export-jsonl", "projection.jsonl", "out.jsonl" }, .{ .mock = false });
    const archive = try ctx.read("out.jsonl");
    const rows = try ctx.jsonLines(archive);
    try expect(rows.len == 3);
    try eql("a", try text(rows[1], "id"));
    try eql("b", try text(rows[2], "id"));
    try has(archive, "restored");
    try not(archive, "hidden");
    try eql(source, try ctx.read("projection.jsonl"));
    inline for (.{ "{}", "{\"content\":null}", "{\"content\":false}" }) |replacement| {
        try ctx.write("projection.jsonl", prefix ++ end ++ replacement ++ "}");
        const failed = try ctx.pi(&.{ "--export-jsonl", "projection.jsonl", "bad.jsonl" }, .{ .mock = false, .success = false });
        try has(failed.stderr, "InvalidSession");
        try expect(!(try ctx.exists("bad.jsonl")));
    }
}

fn isoMilliseconds(stamp: []const u8) bool {
    if (stamp.len != 24) return false;
    for (stamp, 0..) |c, i| {
        const valid = switch (i) {
            4, 7 => c == '-',
            10 => c == 'T',
            13, 16 => c == ':',
            19 => c == '.',
            23 => c == 'Z',
            else => std.ascii.isDigit(c),
        };
        if (!valid) return false;
    }
    return true;
}

fn numeric(value: Json) !f64 {
    return switch (value) {
        .float => value.float,
        .integer => @floatFromInt(value.integer),
        else => error.ExpectedFiniteNumber,
    };
}

fn cursors(ctx: *Case) !void {
    const prefix =
        \\{"type":"session","version":3,"id":"external","cwd":"."}
        \\{"type":"message","id":"m57","parentId":null,"timestamp":"2024-02-29T20:07:13.129Z","message":{"role":"user","content":"old","timestamp":2000}}
        \\{"type":"context_edit","id":"metadata","parentId":"m57","targetId":"m57","replacement":{"content":"adjusted"}}
        \\
    ;
    const old = "{\"type\":\"message\",\"id\":\"sparse-uuid\",\"parentId\":\"metadata\",\"timestamp\":\"not-a-date\",\"message\":{\"role\":\"assistant\",\"timestamp\":23000,\"durationMs\":";
    const suffix =
        \\,"content":"existing"}}
        \\{"type":"label","id":"marker","parentId":"sparse-uuid","targetId":"m57","label":"pin"}
    ;
    const source = prefix ++ old ++ "123.75" ++ suffix;
    try ctx.write("rows.jsonl", source);
    _ = try ctx.pi(&.{ "--session", "rows.jsonl", "-p", "next" }, .{});
    const files = try ctx.sessionFiles();
    try expect(files.len == 1);
    const reply = try ctx.rpc(
        \\{"type":"get_tree"}
        \\{"type":"get_entries","since":"m57"}
        \\{"type":"export_jsonl","outputPath":"active.jsonl"}
        \\
    , &.{ "--session", files[0] });
    try expect(reply.len == 3);
    const tree = try Case.data(reply[0]);
    try expect(try Case.count(tree, "tree") == 1);
    const node = try at(try field(tree, "tree"), 0);
    const entry = try field(node, "entry");
    const message = try field(entry, "message");
    try eql("m57", try text(entry, "id"));
    try eql("2024-02-29T20:07:13.129Z", try text(entry, "timestamp"));
    try eql("pin", try text(node, "label"));
    try expect(try num(message, "timestamp") == 2000);
    try eql("adjusted", try text(try at(try field(message, "content"), 0), "text"));
    const data = try Case.data(reply[1]);
    try expect(try Case.count(data, "entries") == 3);
    const tail = try field(data, "entries");
    for ([_][]const u8{ "sparse-uuid", "m58", "m59" }, 0..) |id, i| try eql(id, try text(try at(tail, i), "id"));
    const head = try at(tail, 0);
    const next = try at(tail, 1);
    const last = try at(tail, 2);
    try eql("m57", try text(head, "parentId"));
    const new_message = try field(next, "message");
    try expect(new_message == .object and new_message.object.get("durationMs") == null);
    try expect(try numeric(try field(try field(head, "message"), "durationMs")) == 123.75);
    const next_duration = try field(try field(last, "message"), "durationMs");
    try expect(try numeric(next_duration) >= 0);
    try eql("1970-01-01T00:00:23.000Z", try text(head, "timestamp"));
    try expect(isoMilliseconds(try text(next, "timestamp")));
    try expect(try ok(reply[2], "success"));
    const archive = try ctx.jsonLines(try ctx.read("active.jsonl"));
    try expect(archive.len >= 6);
    try eql("m57", try text(archive[1], "id"));
    try eql("2024-02-29T20:07:13.129Z", try text(archive[1], "timestamp"));
    try eql("m57", try text(archive[archive.len - 1], "targetId"));
    try expect(try numeric(try field(try field(archive[2], "message"), "durationMs")) == 123.75);
    try expect(try numeric(try field(try field(archive[4], "message"), "durationMs")) == try numeric(next_duration));
    _ = try ctx.pi(&.{ "--session", files[0], "--export", "times.html" }, .{ .mock = false });
    try has(try ctx.read("times.html"), "123.8 ms");
    inline for (.{ "-4", "\"123\"", "true" }) |invalid| {
        try ctx.write("invalid.jsonl", prefix ++ old ++ invalid ++ suffix);
        const failed = try ctx.pi(&.{ "--session", "invalid.jsonl", "--export", "bad.html" }, .{ .mock = false, .success = false });
        try has(failed.stderr, "InvalidDuration");
        try expect(!(try ctx.exists("bad.html")));
    }
    try eql(source, try ctx.read("rows.jsonl"));
}

fn migrationArchiveMarker(ctx: *Case) !void {
    try ctx.env.put("PI_OFFLINE", "1");
    const bom = "\xEF\xBB\xBF";
    const source = "read-only-marked-migration.jsonl";
    const header = "{\"type\":\"session\",\"version\":2,\"id\":\"marker-family\",\"cwd\":\".\"}\n";
    const rows =
        \\{"type":"message","id":"first","parentId":null,"message":{"role":"user","content":"inert migration fixture"}}
        \\{"type":"message","id":"second","parentId":"first","message":{"role":"user","content":"kept source bytes"}}
        \\
    ;
    const raw = bom ++ header ++ rows;
    try ctx.write(source, raw);
    const report = try ctx.pi(&.{ "--migrate-session", source, "--mode", "json" }, .{ .mock = false });
    try eql("{\"scope\":\"session-migration-validation\",\"sourceVersion\":2,\"targetVersion\":3,\"entries\":2}\n", report.stdout);
    try eql("", report.stderr);
    const plain = try ctx.pi(&.{ "--migrate-session", source }, .{ .mock = false });
    try has(plain.stdout, "Pi session v2 -> v3: 2 entries; validated");
    try not(plain.stdout, "inert migration fixture");

    const old_writer = try ctx.pi(&.{ "--migrate-session", source, "--write", "must-not-publish.jsonl" }, .{ .mock = false, .success = false });
    try eql("", old_writer.stdout);
    try expect(old_writer.term == .exited and old_writer.term.exited == 1);
    try expect(!(try ctx.exists("must-not-publish.jsonl")));

    for ([_]struct { bytes: []const u8, invalid_graph: bool }{
        .{ .bytes = bom ++ raw, .invalid_graph = false },
        .{ .bytes = header ++ bom ++ rows, .invalid_graph = false },
        .{ .bytes = raw ++ "{\"type\":\"message\",\"id\":\"first\",\"parentId\":\"second\",\"message\":{\"role\":\"user\",\"content\":\"duplicate inert row\"}}\n", .invalid_graph = true },
    }) |candidate| {
        try ctx.write("invalid-migration-marker.jsonl", candidate.bytes);
        const refused = try ctx.pi(&.{ "--migrate-session", "invalid-migration-marker.jsonl", "--mode", "json" }, .{ .mock = false, .success = false });
        try eql("", refused.stdout);
        try expect(refused.term == .exited and refused.term.exited == 1);
        if (candidate.invalid_graph) try has(refused.stderr, "InvalidSession");
        try not(refused.stderr, "duplicate inert row");
        try eql(candidate.bytes, try ctx.read("invalid-migration-marker.jsonl"));
    }
    try eql(raw, try ctx.read(source));
    try expect(!(try ctx.exists("sessions")));
}

fn migrationJsonValidation(ctx: *Case) !void {
    const valid =
        \\{"type":"session","version":2,"id":"private-fixture-id","cwd":"/fictional-location"}
        \\{"type":"message","id":"first","parentId":null,"message":{"role":"user","content":"private sample text"}}
        \\{"type":"message","id":"second","parentId":"first","message":{"role":"user","content":"unprinted continuation"}}
        \\
    ;
    try ctx.write("validation-source.jsonl", valid);

    const plain = try ctx.pi(&.{ "--migrate-session", "validation-source.jsonl" }, .{ .mock = false });
    try has(plain.stdout, "Pi session v2 -> v3: 2 entries; validated");

    const checked = try ctx.pi(&.{ "--migrate-session", "validation-source.jsonl", "--mode", "json" }, .{ .mock = false });
    try eql("{\"scope\":\"session-migration-validation\",\"sourceVersion\":2,\"targetVersion\":3,\"entries\":2}\n", checked.stdout);
    try eql("", checked.stderr);
    try eql(valid, try ctx.read("validation-source.jsonl"));

    const invalid = valid ++ "{\"type\":\"message\",\"id\":\"first\",\"parentId\":\"second\",\"message\":{\"role\":\"user\",\"content\":\"duplicate reference\"}}\n";
    try ctx.write("validation-invalid.jsonl", invalid);
    const rejected = try ctx.pi(&.{ "--migrate-session", "validation-invalid.jsonl", "--mode", "json" }, .{ .mock = false, .success = false });
    try eql("", rejected.stdout);
    try has(rejected.stderr, "InvalidSession");
    try not(rejected.stderr, "private sample text");
    try eql(invalid, try ctx.read("validation-invalid.jsonl"));

    const mixed = try ctx.pi(
        &.{ "--migrate-session", "validation-source.jsonl", "--mode", "json", "--write", "blocked.jsonl" },
        .{ .mock = false, .success = false },
    );
    try eql("", mixed.stdout);
    try has(mixed.stderr, "ExpectedMigrationArguments");
    try expect(!(try ctx.exists("blocked.jsonl")));
    try expect(!(try ctx.exists("sessions")));
}

fn archiveSha256(bytes: []const u8) [64]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    return std.fmt.bytesToHex(hash, .lower);
}

fn migrationInPlace(ctx: *Case) !void {
    const v1 =
        "{\"type\":\"session\",\"version\":1,\"id\":\"private-fixture\",\"cwd\":\"/fictional\"}\r\n" ++
        "{\"type\":\"message\",\"message\":{\"role\":\"user\",\"content\":\"fictional private first\"}}\r\n" ++
        "{\"type\":\"message\",\"message\":{\"role\":\"hookMessage\",\"content\":\"private custom\"}}\r\n" ++
        "{\"type\":\"compaction\",\"firstKeptEntryIndex\":2,\"summary\":\"private summary\"}\r\n";
    const v2 =
        \\{"type":"session","version":2,"id":"private-fixture","cwd":"/fictional"}
        \\{"type":"message","id":"root","parentId":null,"message":{"role":"user","content":"fictional private first"}}
        \\{"type":"message","id":"other","parentId":"root","message":{"role":"user","content":"inactive private sibling"}}
        \\{"type":"message","id":"live","parentId":"root","message":{"role":"hookMessage","content":"private custom"}}
        \\{"type":"custom","id":"meta","parentId":"live","opaque":{"huge":99999999999999999999999.00123,"role":"hookMessage"}}
    ;
    for ([_][]const u8{ v1, v2 }, 1..) |legacy_bytes, version| {
        const name = try std.fmt.allocPrint(ctx.a, "archive/v{d}.jsonl", .{version});
        const copied_name = try std.fmt.allocPrint(ctx.a, "copy-{d}.jsonl", .{version});
        const backup = try std.fmt.allocPrint(ctx.a, "v{d}.bak", .{version});
        const backup_path = try std.fmt.allocPrint(ctx.a, "archive/{s}", .{backup});
        const source_arg = if (version == 1) try std.fmt.allocPrint(ctx.a, "./{s}", .{name}) else try ctx.path(name);
        try ctx.write(name, legacy_bytes);
        const old_hash = archiveSha256(legacy_bytes);
        _ = try ctx.pi(&.{ "--migrate-session", name, "--write", copied_name }, .{ .mock = false });
        try eql(legacy_bytes, try ctx.read(name));
        try expect(!(try ctx.exists(backup_path)));
        const copied = try ctx.read(copied_name);

        const done = try ctx.pi(&.{ "--migrate-session", source_arg, "--in-place", backup, "--expect-sha256", &old_hash }, .{ .mock = false });
        const entries: usize = if (version == 1) 3 else 4;
        try eql(try std.fmt.allocPrint(ctx.a, "Pi session v{d} -> v3: {d} entries; migrated in place; verified backup retained\n", .{ version, entries }), done.stdout);
        try eql("", done.stderr);
        try eql(legacy_bytes, try ctx.read(backup_path));
        const migrated = try ctx.read(name);
        try eql(copied, migrated);
        const rows = try ctx.jsonLines(migrated);
        try expect(rows.len == entries + 1 and try num(rows[0], "version") == 3);
        try eql("custom", try text(try field(rows[if (version == 1) 2 else 3], "message"), "role"));
        if (version == 1) try eql("legacy-2", try text(rows[3], "firstKeptEntryId")) else {
            try eql("root", try text(rows[2], "parentId"));
            try eql("root", try text(rows[3], "parentId"));
            try has(migrated, "99999999999999999999999.00123");
            try has(migrated, "inactive private sibling");
        }
        const current_hash = archiveSha256(migrated);
        const no_op_leaf = try std.fmt.allocPrint(ctx.a, "unneeded-{d}.bak", .{version});
        const no_op_path = try std.fmt.allocPrint(ctx.a, "archive/{s}", .{no_op_leaf});
        const current = try ctx.pi(&.{ "--migrate-session", name, "--in-place", no_op_leaf, "--expect-sha256", &current_hash }, .{ .mock = false });
        try has(current.stdout, "already current; unchanged");
        try expect(!(try ctx.exists(no_op_path)));
        try eql(migrated, try ctx.read(name));
        try eql(legacy_bytes, try ctx.read(backup_path));
    }
    try expect(!(try ctx.exists("sessions")));
}

fn migrationInPlaceRefusals(ctx: *Case) !void {
    const old =
        \\{"type":"session","version":1,"id":"private-fixture","cwd":"."}
        \\{"type":"message","message":{"role":"user","content":"private OLD"}}
    ;
    const changed =
        \\{"type":"session","version":1,"id":"private-fixture","cwd":"."}
        \\{"type":"message","message":{"role":"user","content":"private NEW"}}
    ;
    const old_hash = archiveSha256(old);
    const changed_hash = archiveSha256(changed);
    try expect(old.len == changed.len);
    try ctx.write("changed.jsonl", changed);
    const stale = try ctx.pi(&.{ "--migrate-session", "changed.jsonl", "--in-place", "stale.bak", "--expect-sha256", &old_hash }, .{ .mock = false, .success = false });
    try has(stale.stderr, "MigrationFileChanged");
    try eql("", stale.stdout);
    try eql(changed, try ctx.read("changed.jsonl"));
    try expect(!(try ctx.exists("stale.bak")));

    try ctx.write("occupied.bak", "keep existing backup exactly");
    const occupied = try ctx.pi(&.{ "--migrate-session", "changed.jsonl", "--in-place", "occupied.bak", "--expect-sha256", &changed_hash }, .{ .mock = false, .success = false });
    try has(occupied.stderr, "PathAlreadyExists");
    try eql(changed, try ctx.read("changed.jsonl"));
    try eql("keep existing backup exactly", try ctx.read("occupied.bak"));

    const malformed = old ++ "\n{";
    const malformed_hash = archiveSha256(malformed);
    try ctx.write("malformed.jsonl", malformed);
    const invalid = try ctx.pi(&.{ "--migrate-session", "malformed.jsonl", "--in-place", "bad.bak", "--expect-sha256", &malformed_hash }, .{ .mock = false, .success = false });
    try eql("", invalid.stdout);
    try not(invalid.stderr, "private OLD");
    try eql(malformed, try ctx.read("malformed.jsonl"));
    try expect(!(try ctx.exists("bad.bak")));

    for ([_][]const u8{ "changed.jsonl", "other/new.bak", "../escape.bak", "NUL.bak" }) |bad_path| {
        const rejected = try ctx.pi(&.{ "--migrate-session", "changed.jsonl", "--in-place", bad_path, "--expect-sha256", &changed_hash }, .{ .mock = false, .success = false });
        try has(rejected.stderr, "InvalidMigrationPath");
        try eql(changed, try ctx.read("changed.jsonl"));
    }
    try expect(!(try ctx.exists("other")));
    if (comptime @import("builtin").os.tag != .windows) {
        try ctx.write("real/deep/linked.jsonl", changed);
        try ctx.makeDir("outer");
        try ctx.dir.symLink(ctx.io, "../real", "outer/link", .{ .is_directory = true });
        const nested = try ctx.pi(&.{ "--migrate-session", "outer/link/deep/linked.jsonl", "--in-place", "blocked.bak", "--expect-sha256", &changed_hash }, .{ .mock = false, .success = false });
        try has(nested.stderr, "InvalidMigrationPath");
        try eql(changed, try ctx.read("real/deep/linked.jsonl"));
        try expect(!(try ctx.exists("real/deep/blocked.bak")));
        try ctx.dir.symLink(ctx.io, "changed.jsonl", "link.jsonl", .{});
        const direct = try ctx.pi(&.{ "--migrate-session", "link.jsonl", "--in-place", "source-link.bak", "--expect-sha256", &changed_hash }, .{ .mock = false, .success = false });
        try has(direct.stderr, "ExpectedMigrationFile");
        try eql(changed, try ctx.read("changed.jsonl"));
        try expect(!(try ctx.exists("source-link.bak")));
    }
    try expect(!(try ctx.exists("sessions")));
}

fn migrationInPlaceHardlinks(ctx: *Case) !void {
    const platform = @import("builtin").os.tag;
    if (comptime platform != .windows and platform != .linux) return error.SkipZigTest;
    const fixture =
        \\{"type":"session","version":1,"id":"fictional-hardlink","cwd":"."}
        \\{"type":"message","message":{"role":"hookMessage","content":"fictional private hardlink witness"}}
    ;
    const first = "hardlinks/legacy.jsonl";
    const second = "hardlinks/alias.jsonl";
    try ctx.write(first, fixture);
    if (comptime platform == .windows) {
        // Native Win32 hardlinks require no symlink privilege. Both full
        // names are constructed only inside this harness-owned directory.
        const Native = struct {
            extern "kernel32" fn CreateHardLinkW(new_path: [*:0]const u16, existing: [*:0]const u16, security: ?*const anyopaque) callconv(.winapi) i32;
        };
        const first_abs = try std.fs.path.join(ctx.a, &.{ ctx.root, "hardlinks", "legacy.jsonl" });
        const second_abs = try std.fs.path.join(ctx.a, &.{ ctx.root, "hardlinks", "alias.jsonl" });
        const first_long = try std.fmt.allocPrint(ctx.a, "\\\\?\\{s}", .{first_abs});
        const second_long = try std.fmt.allocPrint(ctx.a, "\\\\?\\{s}", .{second_abs});
        const first_wide = try std.unicode.utf8ToUtf16LeAllocZ(ctx.a, first_long);
        const second_wide = try std.unicode.utf8ToUtf16LeAllocZ(ctx.a, second_long);
        if (Native.CreateHardLinkW(second_wide.ptr, first_wide.ptr, null) == 0) return error.HardlinkFixtureCreateFailed;
    } else {
        // Both names are bounded relative to the same already-open case
        // directory; use the pinned POSIX linkat entry point without a
        // capability-dependent empty source path or /proc indirection.
        if (std.posix.errno(std.posix.system.linkat(ctx.dir.handle, first, ctx.dir.handle, second, 0)) != .SUCCESS)
            return error.HardlinkFixtureCreateFailed;
    }

    const before = try ctx.dir.statFile(ctx.io, first, .{ .follow_symlinks = false });
    const alias_before = try ctx.dir.statFile(ctx.io, second, .{ .follow_symlinks = false });
    try expect(before.kind == .file and alias_before.kind == .file and before.inode != 0 and before.inode == alias_before.inode);
    try expect(before.nlink == 2 and alias_before.nlink == 2 and before.size == fixture.len and alias_before.size == fixture.len);
    try eql(fixture, try ctx.read(first));
    try eql(fixture, try ctx.read(second));
    const reviewed = archiveSha256(fixture);
    for ([_][]const u8{ first, second }) |requested| {
        const refusal = try ctx.pi(&.{ "--migrate-session", requested, "--in-place", "forbidden.bak", "--expect-sha256", &reviewed }, .{ .mock = false, .success = false });
        try expect(refusal.term == .exited and refusal.term.exited == 1);
        try eql("", refusal.stdout);
        try has(refusal.stderr, "ExpectedMigrationFile");
        try not(refusal.stderr, "fictional private hardlink witness");
        for ([_][]const u8{ first, second }) |name| {
            const observed = try ctx.dir.statFile(ctx.io, name, .{ .follow_symlinks = false });
            try expect(observed.kind == .file and observed.inode == before.inode and observed.nlink == 2 and observed.size == fixture.len);
            try eql(fixture, try ctx.read(name));
        }
        // Both predecessor names still bind the same original inode and
        // no third name (backup, replacement scratch or residue) exists.
        const owned = try ctx.dir.openDir(ctx.io, "hardlinks", .{ .iterate = true, .follow_symlinks = false });
        defer owned.close(ctx.io);
        var iter = owned.iterate();
        var count: usize = 0;
        while (try iter.next(ctx.io)) |entry| {
            try expect(Case.eql(entry.name, "legacy.jsonl") or Case.eql(entry.name, "alias.jsonl"));
            count += 1;
        }
        try expect(count == 2 and !(try ctx.exists("hardlinks/forbidden.bak")));
    }
    try expect(!(try ctx.exists("sessions")));
}

fn migrateReferences(ctx: *Case) !void {
    const root =
        "{\"type\":\"session\",\"version\":3,\"id\":\"portable-fixture\",\"cwd\":\".\"}\r\n" ++
        "{\"type\":\"message\",\"id\":\"base\",\"parentId\":null,\"message\":{\"role\":\"user\",\"content\":\"original start\"}}\r\n" ++
        "{\"type\":\"message\",\"id\":\"side\",\"parentId\":\"base\",\"message\":{\"role\":\"user\",\"content\":\"inactive note\"}}\r\n";
    const active = "{\"type\":\"message\",\"id\":\"active\",\"parentId\":\"base\",\"message\":{\"role\":\"user\",\"content\":\"selected note\"}}\r\n";
    const valid = root ++ active ++
        "{\"type\":\"context_edit\",\"id\":\"edit\",\"parentId\":\"active\",\"targetId\":\"active\",\"replacement\":{\"content\":\"selected revision\"}}\r\n" ++
        "{\"type\":\"label\",\"id\":\"bookmark\",\"parentId\":\"edit\",\"targetId\":\"side\",\"label\":\"alternate label\"}\r\n" ++
        "{\"type\":\"branch_summary\",\"id\":\"summary\",\"parentId\":\"bookmark\",\"fromId\":\"outside-this-copy\",\"summary\":\"abandoned source path\"}\r\n";
    try ctx.write("portable-valid.jsonl", valid);
    const copied = try ctx.pi(&.{ "--migrate-session", "portable-valid.jsonl", "--write", "copy.jsonl" }, .{ .mock = false });
    try has(copied.stdout, "Pi session v3 -> v3: 6 entries; wrote new copy");
    try not(copied.stdout, "selected revision");
    try eql(valid, try ctx.read("portable-valid.jsonl"));
    try eql(valid, try ctx.read("copy.jsonl"));

    // Selected projection can ignore the other branch. Explicit migration
    // checks that branch too before publishing any bytes.
    const invalid = root ++
        "{\"type\":\"context_edit\",\"id\":\"invalid\",\"parentId\":\"side\",\"targetId\":\"missing\",\"replacement\":null}\r\n" ++ active;
    try ctx.write("portable-invalid.jsonl", invalid);
    _ = try ctx.pi(&.{ "--export-jsonl", "portable-invalid.jsonl", "selected.jsonl" }, .{ .mock = false });
    try has(try ctx.read("selected.jsonl"), "selected note");
    try not(try ctx.read("selected.jsonl"), "inactive note");
    const refused = try ctx.pi(&.{ "--migrate-session", "portable-invalid.jsonl", "--write", "refused.jsonl" }, .{ .mock = false, .success = false });
    try eql("", refused.stdout);
    try has(refused.stderr, "InvalidSession");
    try not(refused.stderr, "inactive note");
    try expect(!(try ctx.exists("refused.jsonl")));
    try eql(invalid, try ctx.read("portable-invalid.jsonl"));
    try eql(valid, try ctx.read("copy.jsonl"));
}

fn legacy(ctx: *Case) !void {
    const first =
        \\{"type":"session","id":"legacy","version":1,"cwd":"."}
        \\{"type":"message","message":{"role":"user","content":"old discard"}}
        \\{"type":"message","message":{"role":"hookMessage","content":"retained"}}
        \\{"type":"compaction","firstKeptEntryIndex":2,"summary":"short"}
        \\{"type":"message","message":{"role":"user","content":"last"}}
        \\
    ;
    const second =
        \\{"type":"session","id":"legacy","version":2,"cwd":"."}
        \\{"type":"message","id":"v1","parentId":null,"message":{"role":"user","content":"old discard"}}
        \\{"type":"message","id":"v2","parentId":"v1","message":{"role":"hookMessage","content":"retained"}}
        \\{"type":"compaction","id":"v3","parentId":"v2","firstKeptEntryIndex":2,"firstKeptEntryId":"v2","summary":"short"}
        \\{"type":"message","id":"v4","parentId":"v3","message":{"role":"user","content":"last"}}
        \\
    ;
    for ([_][]const u8{ first, second }, 1..) |input, version| {
        const name = try std.fmt.allocPrint(ctx.a, "legacy-{d}.jsonl", .{version});
        const target = try std.fmt.allocPrint(ctx.a, "migrated-{d}.jsonl", .{version});
        try ctx.write(name, input);
        _ = try ctx.pi(&.{ "--export-jsonl", name, target }, .{ .mock = false });
        const migrated = try ctx.read(target);
        const rows = try ctx.jsonLines(migrated);
        try expect(rows.len > 1 and try num(rows[0], "version") == 3);
        try not(migrated, "old discard");
        try has(migrated, "retained");
        _ = try ctx.pi(&.{ "--session", name, "-p", "follow up" }, .{});
        try eql(input, try ctx.read(name));
    }
}

fn directNamedLeafFailureStatus(ctx: *Case) !void {
    try ctx.env.put("PI_OFFLINE", "1");
    const native =
        \\{"type":"header","id":"fixture-native-leaf","cwd":".","tipId":"alternate"}
        \\{"type":"message","id":"root","role":"user","content":"fictional question","timestamp":1704067200000}
        \\{"type":"message","id":"legacy","parentId":"root","role":"assistant","content":"legacy failure fixture","isError":true,"timestamp":1704067200001}
        \\{"type":"message","id":"limit","parentId":"legacy","role":"assistant","content":"explicit cutoff fixture","stopReason":"length","timestamp":1704067200002}
        \\{"type":"message","id":"alternate","parentId":"legacy","role":"assistant","content":"inactive alternative fixture","stopReason":"stop","timestamp":1704067200003}
        \\
    ;
    const imported =
        \\{"type":"session","version":3,"id":"fixture-pi-leaf","cwd":".","timestamp":"2024-01-01T00:00:00.000Z"}
        \\{"type":"message","id":"root","parentId":null,"timestamp":"2024-01-01T00:00:00.000Z","message":{"role":"user","content":"fictional question","timestamp":1704067200000}}
        \\{"type":"message","id":"legacy","parentId":"root","timestamp":"2024-01-01T00:00:00.001Z","message":{"role":"assistant","content":"legacy failure fixture","isError":true,"timestamp":1704067200001}}
        \\{"type":"message","id":"limit","parentId":"legacy","timestamp":"2024-01-01T00:00:00.002Z","message":{"role":"assistant","content":"explicit cutoff fixture","stopReason":"length","timestamp":1704067200002}}
        \\{"type":"message","id":"alternate","parentId":"legacy","timestamp":"2024-01-01T00:00:00.003Z","message":{"role":"assistant","content":"inactive alternative fixture","stopReason":"stop","timestamp":1704067200003}}
        \\
    ;
    for ([_]struct { source: []const u8, bytes: []const u8 }{
        .{ .source = "native-direct-leaf.jsonl", .bytes = native },
        .{ .source = "pi-direct-leaf.jsonl", .bytes = imported },
    }, 0..) |input, index| {
        const selected = try std.fmt.allocPrint(ctx.a, "direct-leaf-selected-{d}.jsonl", .{index});
        const named = try std.fmt.allocPrint(ctx.a, "direct-leaf-reference-{d}.jsonl", .{index});
        const baseline = try std.fmt.allocPrint(ctx.a, "direct-leaf-default-{d}.jsonl", .{index});
        const saved = try std.fmt.allocPrint(ctx.a, "direct-leaf-saved-{d}.jsonl", .{index});
        const omitted = try std.fmt.allocPrint(ctx.a, "direct-leaf-omit-{d}.jsonl", .{index});
        const invalid = try std.fmt.allocPrint(ctx.a, "direct-leaf-invalid-{d}.jsonl", .{index});
        const invalid_reference = try std.fmt.allocPrint(ctx.a, "direct-leaf-invalid-reference-{d}.jsonl", .{index});
        const resume_output = try std.fmt.allocPrint(ctx.a, "direct-leaf-resume-{d}.jsonl", .{index});
        try ctx.write(input.source, input.bytes);

        const direct = try ctx.pi(&.{ "--export", input.source, "--session-leaf", "limit", selected }, .{ .mock = false });
        try eql("", direct.stderr);
        const reference = try ctx.pi(&.{ "--export-jsonl", input.source, "--session-leaf", "limit", named }, .{ .mock = false });
        try eql("", reference.stderr);
        const selected_bytes = try ctx.read(selected);
        try eql(try ctx.read(named), selected_bytes);
        const rows = try ctx.jsonLines(selected_bytes);
        try expect(rows.len == 4);
        try eql("root", try text(rows[1], "id"));
        try eql("legacy", try text(rows[2], "id"));
        try eql("root", try text(rows[2], "parentId"));
        try eql("error", try text(try field(rows[2], "message"), "stopReason"));
        try eql("limit", try text(rows[3], "id"));
        try eql("legacy", try text(rows[3], "parentId"));
        try eql("length", try text(try field(rows[3], "message"), "stopReason"));
        try has(selected_bytes, "explicit cutoff fixture");
        try not(selected_bytes, "inactive alternative fixture");

        // Without an explicit leaf, the direct convenience route retains
        // its old ordinary status mapping and its default active alternative.
        _ = try ctx.pi(&.{ "--export", input.source, baseline }, .{ .mock = false });
        const default_rows = try ctx.jsonLines(try ctx.read(baseline));
        try expect(default_rows.len == 4);
        try eql("stop", try text(try field(default_rows[2], "message"), "stopReason"));
        try eql("alternate", try text(default_rows[3], "id"));
        try not(try ctx.read(baseline), "explicit cutoff fixture");

        // Existing saved-session selection and explicit omit-hidden mode
        // remain on their own ordinary writers even with a selected leaf.
        _ = try ctx.pi(&.{ "--session", input.source, "--session-leaf", "limit", "--export", saved }, .{ .mock = false });
        _ = try ctx.pi(&.{ "--export", input.source, "--session-leaf", "limit", "--export-omit-hidden-custom", omitted }, .{ .mock = false });
        for ([_][]const u8{ saved, omitted }) |path| {
            const old_bytes = try ctx.read(path);
            const old_rows = try ctx.jsonLines(old_bytes);
            try expect(old_rows.len == 4);
            try eql("legacy", try text(old_rows[2], "id"));
            try eql("stop", try text(try field(old_rows[2], "message"), "stopReason"));
            try eql("limit", try text(old_rows[3], "id"));
            try eql("length", try text(try field(old_rows[3], "message"), "stopReason"));
            try not(old_bytes, "inactive alternative fixture");
        }

        const bad = try ctx.pi(&.{ "--export", input.source, "--session-leaf", "absent-leaf", invalid }, .{ .mock = false, .success = false });
        const bad_reference = try ctx.pi(&.{ "--export-jsonl", input.source, "--session-leaf", "absent-leaf", invalid_reference }, .{ .mock = false, .success = false });
        try expect(bad.term == .exited and bad.term.exited == 1);
        try expect(bad_reference.term == .exited and bad_reference.term.exited == 1);
        try eql("", bad.stdout);
        try eql("", bad_reference.stdout);
        try expect(bad.stderr.len != 0);
        try eql(bad_reference.stderr, bad.stderr);
        try expect(!(try ctx.exists(invalid)));
        try expect(!(try ctx.exists(invalid_reference)));

        const refused_resume = try ctx.pi(&.{ "--resume", "--export", input.source, "--session-leaf", "limit", resume_output }, .{ .mock = false, .success = false });
        try expect(refused_resume.term == .exited and refused_resume.term.exited == 1);
        try eql("", refused_resume.stdout);
        try eql("pi: ConflictingSessions", std.mem.trimEnd(u8, refused_resume.stderr, "\r\n"));
        try expect(!(try ctx.exists(resume_output)));
        const refused_overwrite = try ctx.pi(&.{ "--export", input.source, "--session-leaf", "limit", selected }, .{ .mock = false, .success = false });
        try expect(refused_overwrite.term == .exited and refused_overwrite.term.exited == 1);
        try eql("", refused_overwrite.stdout);
        try eql(selected_bytes, try ctx.read(selected));
        try eql(input.bytes, try ctx.read(input.source));
    }
}

fn namedLegacyAssistantFailure(ctx: *Case) !void {
    try ctx.env.put("PI_OFFLINE", "1");
    const native =
        \\{"type":"header","id":"fixture-native-legacy","cwd":".","tipId":"limit"}
        \\{"type":"message","id":"root","role":"user","content":"fictional question","timestamp":1704067200000}
        \\{"type":"message","id":"legacy","parentId":"root","role":"assistant","content":"legacy non-success fixture","isError":true,"timestamp":1704067200001}
        \\{"type":"message","id":"limit","parentId":"legacy","role":"assistant","content":"explicit typed cutoff fixture","stopReason":"length","timestamp":1704067200002}
        \\
    ;
    const imported =
        \\{"type":"session","version":3,"id":"fixture-pi-legacy","cwd":"."}
        \\{"type":"message","id":"root","parentId":null,"message":{"role":"user","content":"fictional question","timestamp":1704067200000}}
        \\{"type":"message","id":"legacy","parentId":"root","message":{"role":"assistant","content":"legacy non-success fixture","isError":true,"timestamp":1704067200001}}
        \\{"type":"message","id":"limit","parentId":"legacy","message":{"role":"assistant","content":"explicit typed cutoff fixture","stopReason":"length","timestamp":1704067200002}}
        \\
    ;
    for ([_]struct { source: []const u8, bytes: []const u8 }{
        .{ .source = "native-legacy-in.jsonl", .bytes = native },
        .{ .source = "pi-legacy-in.jsonl", .bytes = imported },
    }, 0..) |input, index| {
        const selected = try std.fmt.allocPrint(ctx.a, "legacy-selected-{d}.jsonl", .{index});
        const baseline = try std.fmt.allocPrint(ctx.a, "legacy-default-{d}.jsonl", .{index});
        const reopened = try std.fmt.allocPrint(ctx.a, "legacy-reopened-{d}.jsonl", .{index});
        try ctx.write(input.source, input.bytes);
        const exported = try ctx.pi(&.{ "--export-jsonl", input.source, selected }, .{ .mock = false });
        try eql("", exported.stderr);
        const selected_bytes = try ctx.read(selected);
        const archived = try ctx.jsonLines(selected_bytes);
        try expect(archived.len == 4);
        try eql("legacy", try text(archived[2], "id"));
        try eql("error", try text(try field(archived[2], "message"), "stopReason"));
        try eql("length", try text(try field(archived[3], "message"), "stopReason"));

        _ = try ctx.pi(&.{ "--export", input.source, baseline }, .{ .mock = false });
        const unchanged = try ctx.jsonLines(try ctx.read(baseline));
        try expect(unchanged.len == 4);
        try eql("stop", try text(try field(unchanged[2], "message"), "stopReason"));
        try eql("length", try text(try field(unchanged[3], "message"), "stopReason"));

        _ = try ctx.pi(&.{ "--export-jsonl", selected, reopened }, .{ .mock = false });
        const reopened_bytes = try ctx.read(reopened);
        try not(reopened_bytes, "legacy non-success fixture");
        try has(reopened_bytes, "explicit typed cutoff fixture");
        const refused = try ctx.pi(&.{ "--export-jsonl", input.source, selected }, .{ .mock = false, .success = false });
        try expect(refused.term == .exited and refused.term.exited == 1);
        try eql("", refused.stdout);
        try eql(selected_bytes, try ctx.read(selected));
        try eql(input.bytes, try ctx.read(input.source));
    }
}

fn roundtrip(ctx: *Case) !void {
    try ctx.answersValue(.{
        .{ .content = "", .tool_calls = .{.{ .name = "read", .id = "f1", .arguments = "{\"path\":\"absent.txt\"}" }}, .usage = .{ .input = 13, .output = 4, .reasoning = 1 } },
        .{ .content = "complete" },
    });
    _ = try ctx.pi(&.{ "--session", "native.jsonl", "--name", "sample", "--model", "mock/test", "-p", "read missing file" }, .{});
    const source = try ctx.read("native.jsonl");
    _ = try ctx.pi(&.{ "--export-jsonl", "native.jsonl", "archive.jsonl" }, .{ .mock = false });
    try eql(source, try ctx.read("native.jsonl"));
    const archived = try ctx.read("archive.jsonl");
    const rows = try ctx.jsonLines(archived);
    try expect(rows.len == 6);
    try eql("session", try text(rows[0], "type"));
    try expect(try num(rows[0], "version") == 3);
    try expect(try field(rows[1], "parentId") == .null);
    try eql(try text(rows[1], "id"), try text(rows[2], "parentId"));
    const call = try field(rows[2], "message");
    try ctx.expectJson("{\"path\":\"absent.txt\"}", try field(try at(try field(call, "content"), 0), "arguments"));
    try eql("toolUse", try text(call, "stopReason"));
    try expect(try num(try field(call, "usage"), "reasoning") == 1);
    const result = try field(rows[3], "message");
    try eql("f1", try text(result, "toolCallId"));
    try expect(try ok(result, "isError"));
    const answer = try field(rows[4], "message");
    try eql("test", try text(answer, "model"));
    try eql("mock", try text(answer, "api"));
    try expect(!try ok(answer, "piZigUsageKnown"));
    try expect(!try ok(answer, "piZigCostKnown"));
    try eql("sample", try text(rows[5], "name"));
    for ([_][]const u8{ "archive.jsonl", "native.jsonl" }) |dest| _ = try ctx.pi(&.{ "--export-jsonl", "native.jsonl", dest }, .{ .mock = false, .success = false });
    try eql(archived, try ctx.read("archive.jsonl"));
    try eql(source, try ctx.read("native.jsonl"));
    const messages = try ctx.rpc("{\"type\":\"get_messages\"}\n{\"type\":\"get_session_stats\"}\n", &.{ "--session", "archive.jsonl", "--no-session" });
    try expect(messages.len == 2);
    const list = try field(try Case.data(messages[0]), "messages");
    try expect(list == .array and list.array.items.len > 0);
    try eql("mock", try text(list.array.items[list.array.items.len - 1], "provider"));
    const stats = try Case.data(messages[1]);
    try expect(try num(stats, "usageRecords") == 1);
    try expect(try num(try field(stats, "tokens"), "total") == 17);
    try expect(!try ok(stats, "usageComplete"));
    try expect(try field(stats, "cost") == .null);
}

fn barrierUsage(ctx: *Case) !void {
    const start =
        \\{"type":"session","version":3,"id":"test","cwd":"."}
        \\{"type":"message","id":"u","parentId":null,"message":{"role":"user","content":"before"}}
        \\{"type":"message","id":"a","parentId":"u","message":{"role":"assistant","api":"mock","model":"test","provider":"mock","content":"reply","usage":{"input":901,"output":10}}}
        \\
    ;
    const ask =
        \\{"type":"get_context_usage","id":"approx"}
        \\{"type":"get_session_stats","id":"before"}
        \\{"type":"prompt","message":"next"}
        \\{"type":"get_session_stats","id":"after"}
        \\
    ;
    for ([_][]const u8{
        "{\"type\":\"context_edit\",\"targetId\":\"u\",\"replacement\":{\"content\":\"after\"},\"id\":\"r\",\"parentId\":\"a\"}\n",
        "{\"type\":\"compaction\",\"firstKeptEntryId\":\"u\",\"summary\":\"summary\",\"id\":\"r\",\"parentId\":\"a\"}\n",
    }, 0..) |ending, i| {
        const name = try std.fmt.allocPrint(ctx.a, "barrier-{d}.jsonl", .{i});
        const output = try std.fmt.allocPrint(ctx.a, "barrier-{d}.out.jsonl", .{i});
        try ctx.write(name, try std.mem.concat(ctx.a, u8, &.{ start, ending }));
        _ = try ctx.pi(&.{ "--export-jsonl", name, output }, .{ .mock = false });
        for ([_][]const u8{ name, output }) |source| {
            try ctx.answersValue(.{.{ .content = "fresh", .usage = .{ .input = 110, .output = 5 } }});
            const rows = try ctx.rpc(ask, &.{ "--no-session", "--session", source, "--model", "mock/test", "--context-window", "2000" });
            const before = try uniqueData(ctx, rows, "before");
            const after = try uniqueData(ctx, rows, "after");
            const approx = try uniqueData(ctx, rows, "approx");
            try expect(try num(try field(before, "tokens"), "total") == 911);
            try ctx.expectJson("{\"tokens\":null,\"percent\":null,\"contextWindow\":2000}", try field(before, "contextUsage"));
            try eql("text_estimate", try text(approx, "method"));
            try ctx.expectJson("{\"tokens\":115,\"percent\":5.75,\"contextWindow\":2000}", try field(after, "contextUsage"));
            try expect(try num(try field(after, "tokens"), "total") == 1026);
        }
    }
}

fn uniqueData(ctx: *Case, rows: []const Json, id: []const u8) !Json {
    const hits = try ctx.pick(rows, "id", id);
    try expect(hits.len == 1);
    return Case.data(hits[0]);
}

fn compactedUsage(ctx: *Case) !void {
    const item = .{ .content = "answer", .usage = .{ .input = 7, .output = 3 } };
    try ctx.answersValue([_]@TypeOf(item){item} ** 5);
    const repl = try ctx.pi(&.{ "--session", "counts.jsonl", "-i" }, .{ .input = "/session models\n" ++ ("hi\n" ** 5) ++ "/compact\n/session models\n/quit\n" });
    try has(repl.stdout, "No recorded model usage.");
    try has(repl.stdout, "tokens=50 (complete=true)");
    const summary = try ctx.parse((try ctx.pi(&.{ "--session-stats", "counts.jsonl", "--by-model", "--mode", "json" }, .{ .mock = false })).stdout);
    try expect(try Case.count(summary, "byModel") == 1);
    const groups = try field(summary, "byModel");
    const item_stats = try at(groups, 0);
    try expect(try num(try field(try field(item_stats, "totals"), "tokens"), "total") == 50);
    try expect(try num(try field(item_stats, "byKind"), "assistant") == 5);
    const response = try ctx.rpc("{\"type\":\"get_model_stats\"}\n", &.{ "--no-session", "--session", "counts.jsonl" });
    try expect(response.len == 1);
    const data = try Case.data(response[0]);
    try expect(data == .object and data.object.count() == 2);
    try eql("stored_messages", try text(data, "scope"));
    try expect(Case.jsonEqual(groups, try field(data, "byModel")));
}

fn inclusiveLimit(ctx: *Case) !void {
    const header = "{\"type\":\"header\",\"id\":\"limit\",\"cwd\":\".\"}\n";
    const limit = 32 * 1024 * 1024;
    const block = [_]u8{' '} ** (64 * 1024);
    const file = try ctx.dir.createFile(ctx.io, "boundary.jsonl", .{ .read = true });
    defer file.close(ctx.io);
    try file.writeStreamingAll(ctx.io, header);
    try file.writeStreamingAll(ctx.io, block[header.len..]);
    for (1..(limit / block.len)) |_| try file.writeStreamingAll(ctx.io, &block);
    try expect((try file.stat(ctx.io)).size == limit);
    const result = try ctx.pi(&.{ "--session-stats", "boundary.jsonl", "--mode", "json" }, .{ .mock = false });
    try expect(try num(try ctx.parse(result.stdout), "entries") == 0);
    try file.writeStreamingAll(ctx.io, " ");
    const rejected = try ctx.pi(&.{ "--session-stats", "boundary.jsonl", "--mode", "json" }, .{ .mock = false, .success = false });
    try has(rejected.stderr, "SessionTooLarge");
    try expect((try file.stat(ctx.io)).size == limit + 1);
    try expect(!(try ctx.exists("sessions")));
}
