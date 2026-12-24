//! Archive exports, format selection, private payload exclusions, and inert
//! HTML (the generated page is parsed as text, never opened in a browser).
const std = @import("std");
const Case = @import("case.zig");
const Endpoint = @import("loopback.zig");
const Json = Case.Json;
const expect = std.testing.expect;
const eql = std.testing.expectEqualStrings;
const text = Case.text;
const field = Case.field;
const has = Case.contains;
const not = Case.absent;
const num = Case.number;

pub const cases = .{
    .{ "test_offline_html_reader_links_and_counts_only_the_selected_branch", html },
    .{ "test_export_selects_format_and_uses_saved_profile_without_a_provider", formats },
    .{ "test_offline_export_default_is_exclusive_and_explicit_html_can_replace", defaultDestination },
    .{ "test_cli_saved_export_binds_resolved_archive_identity_before_output", savedExportIdentity },
    .{ "test_export_input_typos_cannot_trigger_provider_calls", typos },
    .{ "test_print_html_export_preflights_destination_and_protects_its_loaded_input", printPreflight },
    .{ "test_interactive_session_stats_and_export_auto_format", interactive },
    .{ "test_rpc_exports_recorded_cost_and_model_changes", rpcCost },
    .{ "test_rpc_html_preserves_recorded_model_cost_and_partial_usage_without_mutation", rpcHtmlRecordedCost },
    .{ "test_rpc_html_exports_an_explicit_inactive_branch_without_selecting_it", rpcBranchHtml },
    .{ "test_rpc_html_export_omits_hidden_custom_only_under_the_existing_file_policy", rpcHtmlOmitHidden },
    .{ "test_rpc_html_empty_output_matches_omission_only_for_clean_saved_current_session", rpcHtmlEmptyCurrent },
    .{ "test_rpc_jsonl_exports_inactive_ancestry_and_keeps_metadata_on_its_tip", rpcBranchJsonl },
    .{ "test_rpc_jsonl_can_omit_hidden_custom_rows_without_breaking_branch_links", rpcJsonlOmitHidden },
    .{ "test_cli_jsonl_export_omits_hidden_custom_only_when_explicitly_requested", cliJsonlOmitHidden },
    .{ "test_cli_jsonl_export_stdout_is_only_the_selected_branch", cliJsonlStdout },
    .{ "test_cli_jsonl_requires_unprojected_stored_active_ancestry", cliJsonlUnprojectedActive },
    .{ "test_cli_jsonl_checks_exact_stored_entry_before_any_archive_projection", cliJsonlUnprojectedEntry },
    .{ "test_cli_html_export_stdout_matches_the_selected_offline_document", cliHtmlStdout },
    .{ "test_cli_html_export_stdout_escapes_only_complete_indented_assistant_fences", cliHtmlIndentedFences },
    .{ "test_cli_and_rpc_html_export_keep_malformed_backtick_info_plain", htmlBacktickInfo },
    .{ "test_cli_piped_html_can_omit_hidden_rows_and_bookmarks", cliHtmlOmitHidden },
    .{ "test_cli_piped_html_accepts_only_one_leading_utf8_archive_marker", pipedHtmlArchiveMarker },
    .{ "test_cli_archive_stdin_requires_explicit_piped_export_and_keeps_branch_rules", cliArchiveStdin },
    .{ "test_cli_piped_selected_archive_writes_only_explicit_new_files", cliArchiveStdinNamedFiles },
    .{ "test_cli_archive_export_rejects_nonancestral_context_edits", cliArchiveRejectsNonancestralEdits },
};

fn tags(ctx: *Case, source: []const u8) !void {
    // Read only start tags outside quoted attributes and comments. The
    // independent parser deliberately never evaluates markup or entities.
    var id_list: std.StringHashMapUnmanaged(void) = .empty;
    var hrefs: std.ArrayList([]const u8) = .empty;
    var visible: [3]usize = @splat(0);
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, source, i, '<')) |start| {
        i = start + 1;
        const next = source[i..];
        if (std.mem.startsWith(u8, next, "!--")) {
            const end = std.mem.indexOfPos(u8, source, i + 3, "-->") orelse return error.UnterminatedComment;
            i = end + 3;
            continue;
        }
        if (i == source.len or !std.ascii.isAlphabetic(source[i])) continue;
        const name_start = i;
        while (i < source.len and (std.ascii.isAlphanumeric(source[i]) or source[i] == '-')) i += 1;
        const name = source[name_start..i];
        for ([_][]const u8{ "style", "code", "article" }, 0..) |tag, index| if (std.ascii.eqlIgnoreCase(name, tag)) {
            visible[index] += 1;
        };
        for ([_][]const u8{ "script", "iframe", "img", "form", "link" }) |tag| try expect(!std.ascii.eqlIgnoreCase(name, tag));
        var closed = false;
        while (i < source.len) {
            if (source[i] == '>') {
                i += 1;
                closed = true;
                break;
            }
            if (std.ascii.isWhitespace(source[i]) or source[i] == '/') {
                i += 1;
                continue;
            }
            const begin = i;
            while (i < source.len and !std.ascii.isWhitespace(source[i]) and source[i] != '>' and source[i] != '=' and source[i] != '/') i += 1;
            const key = source[begin..i];
            if (key.len == 0) return error.BadAttribute;
            while (i < source.len and std.ascii.isWhitespace(source[i])) i += 1;
            if (i == source.len or source[i] != '=') continue;
            i += 1;
            while (i < source.len and std.ascii.isWhitespace(source[i])) i += 1;
            if (i == source.len) return error.BadAttribute;
            var rhs: []const u8 = undefined;
            if (source[i] == '\'' or source[i] == '"') {
                const end = std.mem.indexOfScalarPos(u8, source, i + 1, source[i]) orelse return error.BadQuotedAttribute;
                rhs = source[i + 1 .. end];
                i = end + 1;
            } else {
                const from = i;
                while (i < source.len and !std.ascii.isWhitespace(source[i]) and source[i] != '>') i += 1;
                rhs = source[from..i];
            }
            if (std.ascii.eqlIgnoreCase(key, "id")) try id_list.put(ctx.a, rhs, {});
            if (std.ascii.eqlIgnoreCase(name, "a") and std.ascii.eqlIgnoreCase(key, "href")) try hrefs.append(ctx.a, rhs);
        }
        try expect(closed);
    }
    try std.testing.expectEqualSlices(usize, &.{ 1, 1, 3 }, &visible);
    var first_count: usize = 0;
    for (hrefs.items) |ref| {
        try expect(ref.len >= 2 and ref[0] == '#' and id_list.contains(ref[1..]));
        if (Case.eql(ref, "#entry-1")) first_count += 1;
    }
    try expect(first_count == 3);
}

fn html(ctx: *Case) !void {
    // Fixture-only markup; no navigation or network requests are made.
    const input =
        \\{"type":"header","id":"s","cwd":"local-private-path","tipId":"a2","name":"</time><script>ignored()</script><img src=\"https://example.invalid/t\">","parentSession":"private-parent.jsonl"}
        \\{"type":"message","id":"u","role":"user","content":"<style>not css</style>","piZigLabel":"mark </time><script>ignored()</script><img src=\"https://example.invalid/t\">"}
        \\{"type":"message","id":"off","parentId":"u","role":"assistant","content":"other side","usage":{"input":9999,"output":255},"piZigLabel":"wrong branch"}
        \\{"type":"message","id":"a","parentId":"u","role":"assistant","model":"</time><script>ignored()</script><img src=\"https://example.invalid/t\">","content":"First\n~~~zig\nx < 3\n  <script>\n~~~\nlast","timestamp":1000,"usage":{"input":7,"output":9,"cacheRead":2}}
        \\{"type":"message","id":"a2","parentId":"a","role":"assistant","content":"no usage"}
        \\
    ;
    try ctx.write("test.jsonl", input);
    _ = try ctx.pi(&.{ "--export", "test.jsonl", "reader.html" }, .{ .mock = false });
    const export_text = try ctx.read("reader.html");
    for ([_][]const u8{ "other side", "wrong branch", "local-private-path", "private-parent" }) |private| try not(export_text, private);
    for ([_][]const u8{ "18 <small>partial</small>", "1 of 2 assistant replies", "1970-01-01T00:00:01.000Z", "x &lt; 3", "default-src 'none'", "@media print", "Display filters do not remove data" }) |marker|
        try has(export_text, marker);
    try tags(ctx, export_text);
}

fn formats(ctx: *Case) !void {
    try expect(ctx.env.orderedRemove("PI_SESSION_DIR"));
    try ctx.write("agent/settings.json", "{\"sessionDir\":\"settings-store\"}");
    _ = try ctx.pi(&.{ "--session-id", "source-id", "-p", "saved-for-export" }, .{});
    const store = try ctx.dir.openDir(ctx.io, "settings-store", .{ .iterate = true });
    defer store.close(ctx.io);
    var it = store.iterate();
    var source: ?[]const u8 = null;
    while (try it.next(ctx.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".jsonl")) continue;
        try expect(source == null);
        source = try std.fs.path.join(ctx.a, &.{ "settings-store", entry.name });
    }
    const file = source orelse return error.MissingSession;
    const before = try ctx.read(file);
    _ = try ctx.pi(&.{ "--session", "source-id", "--export", "saved.jsonl" }, .{ .mock = false });
    _ = try ctx.pi(&.{ "--continue", "--export", "recent.html" }, .{ .mock = false });
    _ = try ctx.pi(&.{ "--export", file, "explicit.jsonl" }, .{ .mock = false });
    for ([_][]const u8{ "saved.jsonl", "explicit.jsonl" }) |target| {
        const output = try ctx.read(target);
        const rows = try ctx.jsonLines(output);
        try expect(rows.len > 0 and try num(rows[0], "version") == 3);
        try has(output, "saved-for-export");
    }
    try has(try ctx.read("recent.html"), "saved-for-export");
    _ = try ctx.pi(&.{ "--export", file, "explicit.jsonl" }, .{ .mock = false, .success = false });
    try eql(before, try ctx.read(file));
}

fn defaultDestination(ctx: *Case) !void {
    const source = "saved branch.jsonl";
    const target = "pi-session-saved branch.html";
    const input =
        \\{"type":"header","id":"export-default","cwd":".","tipId":"chosen"}
        \\{"type":"message","id":"root","role":"user","content":"owned export question"}
        \\{"type":"message","id":"sibling","parentId":"root","role":"assistant","content":"off-branch fixture sentinel"}
        \\{"type":"message","id":"chosen","parentId":"root","role":"assistant","content":"selected owned answer"}
        \\
    ;
    try ctx.write(source, input);
    const first = try ctx.pi(&.{ "--export", source }, .{ .mock = false });
    try has(first.stdout, "Exported to: " ++ target);
    const rendered = try ctx.read(target);
    try has(rendered, "selected owned answer");
    try not(rendered, "off-branch fixture sentinel");

    const existing = "existing owned destination must remain unchanged\n";
    try ctx.write(target, existing);
    const collision = try ctx.pi(&.{ "--export", source }, .{ .mock = false, .success = false });
    try expect(collision.term == .exited and collision.term.exited != 0);
    try has(collision.stderr, "pi:");
    try not(collision.stdout, "Exported to:");
    try eql(existing, try ctx.read(target));

    const explicit = try ctx.pi(&.{ "--export", source, target }, .{ .mock = false });
    try has(explicit.stdout, "Exported to: " ++ target);
    try eql(rendered, try ctx.read(target));
    try eql(input, try ctx.read(source));
}

fn savedExportIdentity(ctx: *Case) !void {
    try ctx.env.put("PI_OFFLINE", "1");
    const store = "identity-export-store";
    const alias_path = store ++ "/claimed.jsonl";
    const exact_neighbor = store ++ "/neighbor.jsonl";
    const basename_path = store ++ "/matching.jsonl";
    const catalogue_path = store ++ "/different-basename.jsonl";
    const unrelated =
        \\{"type":"header","id":"already-unrelated","cwd":"."}
        \\{"type":"message","id":"root","role":"user","content":"unrelated archive fixture"}
        \\
    ;
    const neighbor =
        \\{"type":"header","id":"claimed","cwd":"."}
        \\{"type":"message","id":"root","role":"user","content":"exact neighbor must not be chosen"}
        \\
    ;
    const matching =
        \\{"type":"header","id":"matching-long-id","cwd":"."}
        \\{"type":"message","id":"root","role":"user","content":"valid filename prefix fixture"}
        \\
    ;
    const catalogue =
        \\{"type":"header","id":"catalogue-exact","cwd":"."}
        \\{"type":"message","id":"root","role":"user","content":"valid catalogue fixture"}
        \\
    ;
    try ctx.write(alias_path, unrelated);
    try ctx.write(exact_neighbor, neighbor);
    try ctx.write(basename_path, matching);
    try ctx.write(catalogue_path, catalogue);

    const untouched = "existing destination bytes\n";
    try ctx.write("occupied.html", untouched);
    for ([_][]const u8{ "occupied.html", "must-not-create.jsonl" }) |path| {
        const refused = try ctx.pi(&.{ "--session-dir", store, "--session", "claimed", "--export", path }, .{ .mock = false, .success = false });
        try expect(refused.term == .exited and refused.term.exited == 1);
        try eql("", refused.stdout);
        try has(refused.stderr, "SessionChanged");
    }
    try eql(untouched, try ctx.read("occupied.html"));
    try expect(!(try ctx.exists("must-not-create.jsonl")));

    for ([_]struct { selector: []const u8, path: []const u8, content: []const u8 }{
        .{ .selector = alias_path, .path = "explicit-source.html", .content = "unrelated archive fixture" },
        .{ .selector = "matching", .path = "matching-source.jsonl", .content = "valid filename prefix fixture" },
        .{ .selector = "catalogue-ex", .path = "catalogue-source.html", .content = "valid catalogue fixture" },
    }) |sample| {
        _ = try ctx.pi(&.{ "--session-dir", store, "--session", sample.selector, "--export", sample.path }, .{ .mock = false });
        try has(try ctx.read(sample.path), sample.content);
    }
    try eql(unrelated, try ctx.read(alias_path));
    try eql(neighbor, try ctx.read(exact_neighbor));
    try eql(matching, try ctx.read(basename_path));
    try eql(catalogue, try ctx.read(catalogue_path));
}

fn typos(ctx: *Case) !void {
    var fixture: Endpoint = undefined;
    const loopback = try fixture.create(ctx, &.{});
    defer fixture.destroy();
    for ([_][]const []const u8{
        &.{ "--export", "misspelled.json", "out.html" },
        &.{ "--export", "input.txt", "output.jsonl" },
        &.{ "--session", "test.jsonl", "--export", "test.html", "ambiguous" },
        &.{ "--export", "output.html", "@answers.json" },
        &.{ "--export-jsonl", "test.jsonl", "file.jsonl", "--continue" },
    }) |flags| {
        const args = try std.mem.concat(ctx.a, []const u8, &.{ &.{ "--provider", "openai", "--base-url", loopback, "--api-key", "dummy", "--no-session" }, flags });
        _ = try ctx.pi(args, .{ .input = "never send this", .mock = false, .success = false });
    }
    try expect((try fixture.finish()).len == 0);
    _ = try ctx.pi(&.{ "-p", "intentional", "--no-session", "--export", "run.html" }, .{});
    try has(try ctx.read("run.html"), "intentional");
}

fn printPreflight(ctx: *Case) !void {
    // Session content, not the suffix, selects the native loader. Its
    // on-disk input remains protected even when this run is only in memory.
    const source =
        \\{"type":"header","id":"print-source","cwd":".","tipId":"history"}
        \\{"type":"message","id":"history","role":"user","content":"owned historical prompt"}
        \\
    ;
    try ctx.write("owned.html", source);
    const input = try ctx.path("owned.html");
    const pending_input = try ctx.path("future.html");
    const first_save = try ctx.path("ordinary.jsonl");
    try ctx.write("not-a-file.html/keep.txt", "owned directory canary");
    try ctx.write("ready/output.htm", "owned prior destination");
    try ctx.write("ready/ordinary.htm", "owned distinct destination");

    var fixture: Endpoint = undefined;
    const loopback = try fixture.create(ctx, &.{});
    defer fixture.destroy();
    for ([_][]const []const u8{
        &.{ "--no-session", "--export", "absent-parent/output.html" },
        &.{ "--no-session", "--export", "not-a-file.html" },
        &.{ "--no-session", "--session", input, "--export", "owned.html" },
        &.{ "--session", pending_input, "--export", "future.html" },
    }, 0..) |flags, i| {
        const args = try std.mem.concat(ctx.a, []const u8, &.{
            &.{ "--provider", "openai", "--base-url", loopback, "--api-key", "dummy", "-p", "not admitted" },
            flags,
        });
        const refused = try ctx.pi(args, .{ .mock = false, .success = false });
        try expect(refused.term == .exited and refused.term.exited != 0);
        if (i >= 2) try has(refused.stderr, "ExportWouldOverwriteSession");
    }
    try expect((try fixture.finish()).len == 0);
    try expect(!(try ctx.exists("future.html")));
    try eql(source, try ctx.read("owned.html"));
    try eql("owned directory canary", try ctx.read("not-a-file.html/keep.txt"));
    try eql("owned prior destination", try ctx.read("ready/output.htm"));

    try ctx.answersValue(.{.{ .content = "owned export answer" }});
    _ = try ctx.pi(&.{ "--no-session", "--session", input, "-p", "owned export question", "--export", "ready/output.htm" }, .{});
    const rendered = try ctx.read("ready/output.htm");
    for ([_][]const u8{ "owned historical prompt", "owned export question", "owned export answer" }) |marker| try has(rendered, marker);
    try not(rendered, "owned prior destination");
    try eql(source, try ctx.read("owned.html"));

    // An existing, distinct export can be replaced without requiring the
    // unrelated newly reserved native session file to already exist.
    try expect(!(try ctx.exists("ordinary.jsonl")));
    try ctx.answersValue(.{.{ .content = "first saved reply" }});
    _ = try ctx.pi(&.{ "--session", first_save, "-p", "first saved question", "--export", "ready/ordinary.htm" }, .{});
    const persisted = try ctx.read("ordinary.jsonl");
    const exported = try ctx.read("ready/ordinary.htm");
    for ([_][]const u8{ "first saved question", "first saved reply" }) |marker| {
        try has(persisted, marker);
        try has(exported, marker);
    }
    try not(exported, "owned distinct destination");
    try eql(source, try ctx.read("owned.html"));
}

fn interactive(ctx: *Case) !void {
    try ctx.answersValue(.{.{ .content = "ack", .usage = .{ .input = 6, .output = 3 } }});
    const output = try ctx.pi(&.{ "-i", "--no-session" }, .{ .input = "hello\n/session\n/export test.JSONL\n/quit\n" });
    for ([_][]const u8{ "tokens=9", "usage reported=1/1", "cost=unknown" }) |marker| try has(output.stdout, marker);
    const rows = try ctx.jsonLines(try ctx.read("test.JSONL"));
    try expect(rows.len > 0);
    try eql("session", try text(rows[0], "type"));
    try expect(try num(rows[0], "version") == 3);
    try has(try std.json.Stringify.valueAlloc(ctx.a, rows[rows.len - 1], .{}), "ack");
}

fn rpcCost(ctx: *Case) !void {
    const cost = .{ .input = 0.1, .output = 0.2, .cacheRead = 0, .cacheWrite = 0, .total = 0.31, .totalFromProvider = true };
    const row = .{ .content = "x", .usage = .{ .input = 1, .output = 3, .cost = cost } };
    try ctx.answersValue([_]@TypeOf(row){ row, row });
    const events = try ctx.rpc(
        \\{"type":"prompt","message":"first"}
        \\{"type":"set_model","provider":"mock","modelId":"updated"}
        \\{"type":"prompt","message":"second"}
        \\{"type":"export_jsonl","outputPath":"priced.jsonl"}
        \\{"type":"get_session_stats"}
        \\
    , &.{"--no-session"});
    try expect(events.len > 0);
    const data = try Case.data(events[events.len - 1]);
    const price = try field(data, "cost");
    try expect(price == .float);
    try std.testing.expectApproxEqAbs(@as(f64, 0.62), price.float, 0.0000001);
    try expect(try num(data, "providerBilledRecords") == 2);
    try eql("reported", try text(data, "costBasis"));
    const rows = try ctx.jsonLines(try ctx.read("priced.jsonl"));
    var found: std.ArrayList(Json) = .empty;
    for (rows) |entry| {
        if (entry != .object) continue;
        const message = entry.object.get("message") orelse continue;
        if (Case.eql(try text(message, "role"), "assistant")) try found.append(ctx.a, message);
    }
    try expect(found.items.len == 2);
    try eql("mock", try text(found.items[0], "model"));
    try eql("updated", try text(found.items[1], "model"));
    try ctx.expectJson(try std.json.Stringify.valueAlloc(ctx.a, cost, .{}), try field(try field(found.items[1], "usage"), "cost"));
}

fn rpcHtmlRecordedCost(ctx: *Case) !void {
    const source = "owned-rpc-html-cost.jsonl";
    const inferred = "pi-session-owned-rpc-html-cost.html";
    const explicit = "owned-rpc-html-explicit.html";
    const input =
        \\{"type":"header","id":"owned-rpc-html-cost","cwd":".","tipId":"unreported"}
        \\{"type":"message","id":"q1","role":"user","content":"fictional first question"}
        \\{"type":"message","id":"reported","parentId":"q1","role":"assistant","provider":"fixture-first","model":"model-reported","content":"BILLED-RECEIPT-MARKER","usage":{"input":4,"output":3,"cacheRead":2,"cacheWrite":1,"totalTokens":10,"cost":{"input":0.125,"output":0.125,"cacheRead":0,"cacheWrite":0,"total":0.25,"totalFromProvider":true}}}
        \\{"type":"message","id":"inactive","parentId":"q1","role":"assistant","provider":"fixture-inactive","model":"model-inactive","content":"INACTIVE-RECEIPT-MARKER","usage":{"input":9000,"output":999,"totalTokens":9999,"cost":{"input":5.5,"output":0,"cacheRead":0,"cacheWrite":0,"total":5.5,"totalFromProvider":true}}}
        \\{"type":"message","id":"q2","parentId":"reported","role":"user","content":"fictional changed model question"}
        \\{"type":"message","id":"estimated","parentId":"q2","role":"assistant","provider":"fixture-second","model":"model-estimated","content":"ESTIMATED-RECEIPT-MARKER","usage":{"input":8,"output":6,"cacheRead":4,"cacheWrite":2,"totalTokens":20,"cost":{"input":0.5,"output":0.25,"cacheRead":0,"cacheWrite":0,"total":0.75,"totalFromProvider":false,"estimateSource":"local"}}}
        \\{"type":"message","id":"q3","parentId":"estimated","role":"user","content":"fictional unpriced question"}
        \\{"type":"message","id":"unpriced","parentId":"q3","role":"assistant","provider":"fixture-second","model":"model-no-cost","content":"UNPRICED-RECEIPT-MARKER","usage":{"input":2,"output":5,"totalTokens":7}}
        \\{"type":"message","id":"q4","parentId":"unpriced","role":"user","content":"fictional unreported question"}
        \\{"type":"message","id":"unreported","parentId":"q4","role":"assistant","provider":"fixture-third","model":"model-no-usage","content":"MISSING-USAGE-MARKER"}
        \\
    ;
    try ctx.write(source, input);
    try ctx.answers(&.{});
    const replies = try ctx.rpc(
        \\{"type":"get_entries","id":"before"}
        \\{"type":"export_html","id":"explicit","outputPath":"owned-rpc-html-explicit.html"}
        \\{"type":"export_html","id":"inferred"}
        \\{"type":"get_entries","id":"after"}
        \\
    , &.{ "--session", source, "--no-tools", "--no-mcp" });
    try expect(replies.len == 4);
    const initial = try Case.data(replies[0]);
    try eql("unreported", try text(initial, "leafId"));
    try expect(Case.jsonEqual(initial, try Case.data(replies[3])));
    try ctx.expectJson("{\"type\":\"response\",\"id\":\"explicit\",\"command\":\"export_html\",\"success\":true,\"data\":{\"path\":\"" ++ explicit ++ "\"}}", replies[1]);
    try ctx.expectJson("{\"type\":\"response\",\"id\":\"inferred\",\"command\":\"export_html\",\"success\":true,\"data\":{\"path\":\"" ++ inferred ++ "\"}}", replies[2]);

    const document = try ctx.read(explicit);
    try eql(document, try ctx.read(inferred));
    try has(document, "<dt>Reported tokens</dt><dd>37 <small>partial</small>");
    try has(document, "Usage available for 3 of 4 assistant replies.");
    try has(document, "Active branch only");
    for ([_][]const u8{ "INACTIVE-RECEIPT-MARKER", "fixture-inactive/model-inactive", "9999 total tokens", "USD 5.500000", "USD 0.000000" }) |absent_marker| try not(document, absent_marker);
    try expect(std.mem.count(u8, document, "<div class=\"usage\">") == 3);
    try expect(std.mem.count(u8, document, "Provider total USD ") == 1);
    try expect(std.mem.count(u8, document, "Recorded estimate USD ") == 1);

    // Locate each complete rendered entry independently, so a price or model
    // printed on the wrong reply cannot satisfy a document-wide assertion.
    const Article = struct {
        fn forMarker(rendered: []const u8, content_marker: []const u8) ![]const u8 {
            var sections = std.mem.splitSequence(u8, rendered, "<article ");
            _ = sections.next();
            var found: ?[]const u8 = null;
            while (sections.next()) |section| {
                const ending = std.mem.indexOf(u8, section, "</article>") orelse return error.TestUnexpectedResult;
                const article = section[0..ending];
                if (std.mem.indexOf(u8, article, content_marker) == null) continue;
                try expect(found == null);
                found = article;
            }
            return found orelse error.TestUnexpectedResult;
        }
    };
    const billed = try Article.forMarker(document, "BILLED-RECEIPT-MARKER");
    const estimated = try Article.forMarker(document, "ESTIMATED-RECEIPT-MARKER");
    const unpriced = try Article.forMarker(document, "UNPRICED-RECEIPT-MARKER");
    const unreported = try Article.forMarker(document, "MISSING-USAGE-MARKER");
    try has(billed, "fixture-first/model-reported");
    try has(billed, "4 input · 3 output · 2 cache read · 1 cache write · 10 total tokens");
    try has(billed, "Provider total USD 0.250000");
    try not(billed, "Recorded estimate USD");
    try not(billed, "fixture-second/model-estimated");
    try has(estimated, "fixture-second/model-estimated");
    try has(estimated, "8 input · 6 output · 4 cache read · 2 cache write · 20 total tokens");
    try has(estimated, "Recorded estimate USD 0.750000");
    try not(estimated, "Provider total USD");
    try not(estimated, "fixture-first/model-reported");
    try has(unpriced, "fixture-second/model-no-cost");
    try has(unpriced, "2 input · 5 output · 0 cache read · 0 cache write · 7 total tokens");
    try not(unpriced, "USD ");
    try has(unreported, "fixture-third/model-no-usage");
    try not(unreported, "<div class=\"usage\">");
    try not(unreported, "total tokens");
    try not(unreported, "USD ");
    try eql(input, try ctx.read(source));
}

fn rpcBranchHtml(ctx: *Case) !void {
    const source = "branch-export.jsonl";
    const input =
        \\{"type":"header","id":"branch-export","cwd":".","tipId":"active"}
        \\{"type":"message","id":"root","role":"user","content":"shared export root"}
        \\{"type":"message","id":"other","parentId":"root","role":"assistant","content":"left archived marker"}
        \\{"type":"message","id":"active","parentId":"root","role":"assistant","content":"right selected marker"}
        \\
    ;
    try ctx.write(source, input);
    try ctx.write("unchanged.html", "leave this owned destination unchanged");
    const result = try ctx.rpc(
        \\{"type":"get_entries","id":"before"}
        \\{"type":"export_html","id":"branch","entryId":"other","outputPath":"branch.html"}
        \\{"type":"export_html","id":"unknown","entryId":"missing","outputPath":"unchanged.html"}
        \\{"type":"export_html","id":"missing-path","entryId":"other"}
        \\{"type":"export_html","id":"bad-type","entryId":null,"outputPath":"invalid.html"}
        \\{"type":"export_html","id":"legacy","outputPath":"active.html"}
        \\{"type":"get_entries","id":"after"}
        \\
    , &.{ "--session", source });
    for ([_][]const u8{ "before", "after" }) |id| {
        const rows = try ctx.pick(result, "id", id);
        try expect(rows.len == 1);
        try eql("active", try text(try Case.data(rows[0]), "leafId"));
    }
    const branch = try ctx.pick(result, "id", "branch");
    try expect(branch.len == 1);
    try eql("branch.html", try text(try Case.data(branch[0]), "path"));
    const active = try ctx.pick(result, "id", "legacy");
    try expect(active.len == 1);
    try eql("active.html", try text(try Case.data(active[0]), "path"));
    const failures = [_][]const u8{ "unknown", "missing-path", "bad-type" };
    const reasons = [_][]const u8{ "UnknownEntry", "BranchExportRequiresOutputPath", "ExpectedNonEmptyString" };
    for (failures, reasons) |id, reason| {
        const rows = try ctx.pick(result, "id", id);
        try expect(rows.len == 1);
        try eql(reason, try text(rows[0], "error"));
    }

    const branch_html = try ctx.read("branch.html");
    try has(branch_html, "shared export root");
    try has(branch_html, "left archived marker");
    try not(branch_html, "right selected marker");
    try has(branch_html, "Requested branch only");
    try not(branch_html, "Active branch only");
    const active_html = try ctx.read("active.html");
    try has(active_html, "shared export root");
    try has(active_html, "right selected marker");
    try not(active_html, "left archived marker");
    try has(active_html, "Active branch only");
    try not(active_html, "Requested branch only");
    try eql("leave this owned destination unchanged", try ctx.read("unchanged.html"));
    try expect(!(try ctx.exists("invalid.html")));
    try expect(!(try ctx.exists("pi-session-branch-export.html")));
    try eql(input, try ctx.read(source));
}

fn rpcBranchJsonl(ctx: *Case) !void {
    const source = "source-branch.jsonl";
    const input =
        \\{"type":"header","id":"branch-exchange","name":"Owned title","cwd":".","tipId":"current"}
        \\{"type":"message","id":"root","role":"user","content":"owned question"}
        \\{"type":"message","id":"alternate","parentId":"root","role":"assistant","content":"archived answer","piZigLabel":"side bookmark"}
        \\{"type":"message","id":"current","parentId":"root","role":"assistant","content":"selected answer"}
        \\
    ;
    try ctx.write(source, input);
    const replies = try ctx.rpc(
        \\{"id":"branch","type":"export_jsonl","entryId":"alternate","outputPath":"alternate.jsonl"}
        \\{"id":"bad","type":"export_jsonl","entryId":"missing","outputPath":"unknown.jsonl"}
        \\{"id":"active","type":"get_entries"}
        \\
    , &.{ "--session", source });
    const branch = try ctx.pick(replies, "id", "branch");
    try expect(branch.len == 1);
    try ctx.expectJson(
        \\{"path":"alternate.jsonl","version":3,"branchOnly":true,"entryId":"alternate"}
    , try Case.data(branch[0]));
    const bad = try ctx.pick(replies, "id", "bad");
    try expect(bad.len == 1);
    try eql("UnknownEntry", try text(bad[0], "error"));
    const active = try ctx.pick(replies, "id", "active");
    try expect(active.len == 1);
    try eql("current", try text(try Case.data(active[0]), "leafId"));

    const exchange = try ctx.read("alternate.jsonl");
    try has(exchange, "archived answer");
    try not(exchange, "selected answer");
    const rows = try ctx.jsonLines(exchange);
    try expect(rows.len == 5);
    try eql("alternate", try text(rows[2], "id"));
    try eql("label", try text(rows[3], "type"));
    try eql("alternate", try text(rows[3], "targetId"));
    try eql("alternate", try text(rows[3], "parentId"));
    try eql("session_info", try text(rows[4], "type"));
    try eql(try text(rows[3], "id"), try text(rows[4], "parentId"));
    try expect(!(try ctx.exists("unknown.jsonl")));
    try eql(input, try ctx.read(source));
}

fn rpcHtmlOmitHidden(ctx: *Case) !void {
    const source = "rpc-html-private-fixture.jsonl";
    const inferred = "pi-session-rpc-html-private-fixture.html";
    const input =
        \\{"type":"header","id":"fictional-html-omit","cwd":".","tipId":"active"}
        \\{"type":"message","id":"q","role":"user","content":"shared fictional question"}
        \\{"type":"message","id":"WITHHELD-HTML-ID","parentId":"q","role":"custom","display":false,"content":"WITHHELD-HTML-BODY","piZigLabel":"WITHHELD-HTML-BOOKMARK"}
        \\{"type":"message","id":"shown","parentId":"WITHHELD-HTML-ID","role":"custom","display":true,"content":"fictional visible custom","piZigLabel":"fictional shown bookmark"}
        \\{"type":"message","id":"chosen","parentId":"shown","role":"assistant","content":"fictional requested <answer>"}
        \\{"type":"message","id":"active","parentId":"WITHHELD-HTML-ID","role":"assistant","content":"fictional active answer"}
        \\
    ;
    try ctx.write(source, input);
    try ctx.write("selected.html", "replace this existing explicit destination");
    try ctx.write("held.html", "leave this refused destination unchanged");
    try ctx.answers(&.{});
    const flags: []const []const u8 = &.{ "--session", source, "--no-tools", "--no-mcp" };
    const replies = try ctx.rpc(
        \\{"type":"get_entries","id":"before"}
        \\{"type":"export_html","id":"legacy","entryId":"chosen","outputPath":"legacy.html"}
        \\{"type":"export_html","id":"false","entryId":"chosen","outputPath":"false.html","omitHiddenCustom":false}
        \\{"type":"export_html","id":"branch","entryId":"chosen","outputPath":"selected.html","omitHiddenCustom":true}
        \\{"type":"export_html","id":"active","omitHiddenCustom":true}
        \\{"type":"export_html","id":"bad-flag","outputPath":"invalid.html","omitHiddenCustom":null}
        \\{"type":"export_html","id":"missing","entryId":"missing","outputPath":"held.html","omitHiddenCustom":true}
        \\{"type":"export_html","id":"missing-path","entryId":"chosen","omitHiddenCustom":true}
        \\{"type":"export_html","id":"bad-format","outputPath":"invalid.txt","omitHiddenCustom":true}
        \\{"type":"get_entries","id":"after"}
        \\
    , flags);
    const ids = [_][]const u8{ "before", "legacy", "false", "branch", "active", "bad-flag", "missing", "missing-path", "bad-format", "after" };
    try expect(replies.len == ids.len);
    for (replies, ids, 0..) |row, id, index| {
        try eql("response", try text(row, "type"));
        try eql(id, try text(row, "id"));
        try expect((try Case.truth(row, "success")) == (index < 5 or index == 9));
    }
    for (replies[1..5], [_][]const u8{ "legacy.html", "false.html", "selected.html", inferred }) |row, path| {
        try eql("export_html", try text(row, "command"));
        const data = try Case.data(row);
        try expect(data.object.count() == 1);
        try eql(path, try text(data, "path"));
    }
    for (replies[5..9], [_][]const u8{ "ExpectedBoolean", "UnknownEntry", "BranchExportRequiresOutputPath", "ExpectedHtmlPath" }) |row, reason| {
        try eql(reason, try text(row, "error"));
        try expect(!row.object.contains("data"));
    }
    const before = try Case.data(replies[0]);
    try eql("active", try text(before, "leafId"));
    try expect(Case.jsonEqual(before, try Case.data(replies[9])));
    try eql(input, try ctx.read(source));
    try eql("leave this refused destination unchanged", try ctx.read("held.html"));
    try expect(!try ctx.exists("invalid.html"));
    try expect(!try ctx.exists("invalid.txt"));

    const ordinary = try ctx.read("legacy.html");
    try eql(ordinary, try ctx.read("false.html"));
    try has(ordinary, "WITHHELD-HTML-ID");
    try has(ordinary, "WITHHELD-HTML-BOOKMARK");
    try has(ordinary, "[hidden custom message]");
    try not(ordinary, "WITHHELD-HTML-BODY");
    const selected = try ctx.read("selected.html");
    const current = try ctx.read(inferred);
    for ([_][]const u8{ selected, current }) |document| {
        try has(document, "shared fictional question");
        try not(document, "WITHHELD-HTML-");
        try not(document, "[hidden custom message]");
    }
    try has(selected, "Requested branch only");
    try has(selected, "<dt>Context entries</dt><dd>3</dd>");
    try has(selected, "href=\"#entry-2\">fictional shown bookmark</a>");
    try has(selected, "fictional requested &lt;answer&gt;");
    try not(selected, "fictional active answer");
    try has(current, "Active branch only");
    try has(current, "<dt>Context entries</dt><dd>2</dd>");
    try has(current, "fictional active answer");
    try not(current, "fictional requested");

    const held = try ctx.rpc("{\"type\":\"export_html\",\"id\":\"existing-default\",\"omitHiddenCustom\":true}\n", flags);
    try expect(held.len == 1 and !try Case.truth(held[0], "success"));
    try expect(!held[0].object.contains("data"));
    try eql(current, try ctx.read(inferred));
    try eql(input, try ctx.read(source));
}

fn rpcHtmlEmptyCurrent(ctx: *Case) !void {
    const source = "owned-empty-default.jsonl";
    const inferred = "pi-session-owned-empty-default.html";
    const input =
        \\{"type":"header","id":"owned-empty-default","cwd":".","tipId":"active"}
        \\{"type":"message","id":"q","role":"user","content":"fictional question"}
        \\{"type":"message","id":"WITHHELD-EMPTY-ID","parentId":"q","role":"custom","display":false,"content":"WITHHELD-EMPTY-BODY","piZigLabel":"WITHHELD-EMPTY-LABEL"}
        \\{"type":"message","id":"other","parentId":"q","role":"assistant","content":"inactive alternative"}
        \\{"type":"message","id":"active","parentId":"WITHHELD-EMPTY-ID","role":"assistant","content":"active fictional answer"}
        \\
    ;
    try ctx.write(source, input);
    try ctx.answers(&.{});
    const flags: []const []const u8 = &.{ "--session", source, "--no-tools", "--no-mcp" };
    const omitted = try ctx.rpc(
        \\{"type":"get_entries","id":"before"}
        \\{"type":"export_html","id":"default","omitHiddenCustom":true}
        \\{"type":"export_html","id":"occupied-default","omitHiddenCustom":true}
        \\{"type":"export_html","id":"occupied-empty","outputPath":"","omitHiddenCustom":true}
        \\{"type":"get_entries","id":"after"}
        \\
    , flags);
    try expect(omitted.len == 5);
    try ctx.expectJson("{\"type\":\"response\",\"id\":\"default\",\"command\":\"export_html\",\"success\":true,\"data\":{\"path\":\"" ++ inferred ++ "\"}}", omitted[1]);
    try expect(!try Case.truth(omitted[2], "success") and !try Case.truth(omitted[3], "success"));
    try eql("occupied-default", try text(omitted[2], "id"));
    try eql("occupied-empty", try text(omitted[3], "id"));
    try eql(try text(omitted[2], "error"), try text(omitted[3], "error"));
    try expect(!omitted[2].object.contains("data") and !omitted[3].object.contains("data"));
    const before = try Case.data(omitted[0]);
    try eql("active", try text(before, "leafId"));
    try expect(Case.jsonEqual(before, try Case.data(omitted[4])));
    try eql(input, try ctx.read(source));
    const document = try ctx.read(inferred);
    try has(document, "active fictional answer");
    try not(document, "inactive alternative");
    try not(document, "WITHHELD-EMPTY-");
    try not(document, "[hidden custom message]");

    // Reset only the owned output fixture; the original source stays intact.
    try ctx.dir.deleteFile(ctx.io, inferred);
    try ctx.write("explicit-empty-control.html", "replace only this explicit output");
    const empty = try ctx.rpc(
        \\{"type":"get_entries","id":"before"}
        \\{"type":"export_html","id":"default","outputPath":"","omitHiddenCustom":true}
        \\{"type":"export_html","id":"whitespace","outputPath":" \t"}
        \\{"type":"export_html","id":"null","outputPath":null}
        \\{"type":"export_html","id":"number","outputPath":0}
        \\{"type":"export_html","id":"branch-empty","entryId":"other","outputPath":""}
        \\{"type":"export_html","id":"branch-omitted","entryId":"other"}
        \\{"type":"export_html","id":"bad-flag","outputPath":"","omitHiddenCustom":null}
        \\{"type":"export_html","id":"explicit","outputPath":"explicit-empty-control.html","omitHiddenCustom":true}
        \\{"type":"get_entries","id":"after"}
        \\
    , flags);
    try expect(empty.len == 10);
    try expect(Case.jsonEqual(omitted[1], empty[1]));
    for (empty[2..8], [_][]const u8{ "whitespace", "null", "number", "branch-empty", "branch-omitted", "bad-flag" }, [_][]const u8{ "ExpectedNonEmptyString", "ExpectedNonEmptyString", "ExpectedNonEmptyString", "ExpectedNonEmptyString", "BranchExportRequiresOutputPath", "ExpectedBoolean" }) |row, id, reason| {
        try eql(id, try text(row, "id"));
        try expect(!try Case.truth(row, "success"));
        try eql(reason, try text(row, "error"));
        try expect(!row.object.contains("data"));
    }
    try ctx.expectJson("{\"type\":\"response\",\"id\":\"explicit\",\"command\":\"export_html\",\"success\":true,\"data\":{\"path\":\"explicit-empty-control.html\"}}", empty[8]);
    try expect(Case.jsonEqual(before, try Case.data(empty[0])));
    try expect(Case.jsonEqual(before, try Case.data(empty[9])));
    try eql(document, try ctx.read(inferred));
    try eql(document, try ctx.read("explicit-empty-control.html"));
    try eql(input, try ctx.read(source));

    const pending = try ctx.rpc(
        \\{"type":"set_session_name","id":"title","name":"fictional pending title"}
        \\{"type":"get_state","id":"before"}
        \\{"type":"export_html","id":"empty","outputPath":""}
        \\{"type":"get_state","id":"after"}
        \\
    , &.{ "--no-tools", "--no-mcp" });
    try expect(pending.len == 4 and try Case.truth(pending[0], "success"));
    try expect(!try Case.truth(pending[2], "success"));
    try eql("ExpectedNonEmptyString", try text(pending[2], "error"));
    const pending_state = try Case.data(pending[1]);
    try expect(Case.jsonEqual(pending_state, try Case.data(pending[3])));
    const pending_full = try text(pending_state, "sessionFile");
    const pending_relative = try std.fs.path.join(ctx.a, &.{ "sessions", std.fs.path.basename(pending_full) });
    try eql(try ctx.path(pending_relative), pending_full);
    try expect(!try ctx.exists(pending_relative));
    const pending_default = try std.fmt.allocPrint(ctx.a, "pi-session-{s}.html", .{std.fs.path.stem(pending_full)});
    try expect(!try ctx.exists(pending_default));
    const volatile_export = try ctx.rpc(
        \\{"type":"export_html","id":"empty","outputPath":""}
        \\
    , &.{ "--no-session", "--no-tools", "--no-mcp" });
    try expect(volatile_export.len == 1 and !try Case.truth(volatile_export[0], "success"));
    try eql("ExpectedNonEmptyString", try text(volatile_export[0], "error"));
    try expect(!try ctx.exists("session.html"));
    try eql(input, try ctx.read(source));
}

fn rpcJsonlOmitHidden(ctx: *Case) !void {
    const source = "owned-hidden-branch.jsonl";
    const input =
        \\{"type":"header","id":"owned-omit-custom","name":"Owned archive title","cwd":".","tipId":"active"}
        \\{"type":"message","id":"private-root","role":"custom","display":false,"content":"private-body-root","piZigLabel":"private-bookmark-root"}
        \\{"type":"message","id":"question","parentId":"private-root","role":"user","content":"ordinary preserved question"}
        \\{"type":"message","id":"private-hop","parentId":"question","role":"custom","display":false,"content":"private-body-hop","piZigLabel":"private-bookmark-hop"}
        \\{"type":"message","id":"shown","parentId":"private-hop","role":"custom","display":true,"content":"shown-custom-body","piZigLabel":"shown-bookmark"}
        \\{"type":"message","id":"private-tip","parentId":"shown","role":"custom","display":false,"content":"private-body-tip","piZigLabel":"private-bookmark-tip"}
        \\{"type":"message","id":"active","parentId":"question","role":"assistant","content":"other branch remains active"}
        \\
    ;
    try ctx.write(source, input);
    const replies = try ctx.rpc(
        \\{"id":"legacy","type":"export_jsonl","entryId":"private-tip","outputPath":"legacy.jsonl"}
        \\{"id":"false","type":"export_jsonl","entryId":"private-tip","outputPath":"false.jsonl","omitHiddenCustom":false}
        \\{"id":"filtered","type":"export_jsonl","entryId":"private-tip","outputPath":"selected.jsonl","omitHiddenCustom":true}
        \\{"id":"active","type":"export_jsonl","outputPath":"current.jsonl","omitHiddenCustom":true}
        \\{"id":"empty","type":"export_jsonl","entryId":"private-root","outputPath":"empty.jsonl","omitHiddenCustom":true}
        \\{"id":"bad","type":"export_jsonl","outputPath":"invalid.jsonl","omitHiddenCustom":"true"}
        \\{"id":"missing","type":"export_jsonl","entryId":"no-such-entry","outputPath":"missing.jsonl","omitHiddenCustom":true}
        \\{"id":"state","type":"get_entries"}
        \\
    , &.{ "--session", source });
    for ([_][]const u8{ "legacy", "false", "filtered", "active", "empty" }) |id| {
        const reply = try ctx.pick(replies, "id", id);
        try expect(reply.len == 1);
        _ = try Case.data(reply[0]);
    }
    const problems = [_][]const u8{ "bad", "missing" };
    const reasons = [_][]const u8{ "ExpectedBoolean", "UnknownEntry" };
    for (problems, reasons) |id, reason| {
        const reply = try ctx.pick(replies, "id", id);
        try expect(reply.len == 1);
        try eql(reason, try text(reply[0], "error"));
    }
    try expect(!(try ctx.exists("invalid.jsonl")));
    try expect(!(try ctx.exists("missing.jsonl")));
    for ([_][]const u8{ "legacy.jsonl", "false.jsonl" }) |path| {
        const previous = try ctx.read(path);
        try has(previous, "private-body-tip");
        try has(previous, "private-bookmark-root");
    }

    const selected = try ctx.read("selected.jsonl");
    try not(selected, "private-");
    try not(selected, "other branch remains active");
    try has(selected, "ordinary preserved question");
    try has(selected, "shown-custom-body");
    try has(selected, "shown-bookmark");
    const rows = try ctx.jsonLines(selected);
    try expect(rows.len == 5);
    try eql("question", try text(rows[1], "id"));
    try expect((try field(rows[1], "parentId")) == .null);
    try eql("shown", try text(rows[2], "id"));
    try eql("question", try text(rows[2], "parentId"));
    try eql("label", try text(rows[3], "type"));
    try eql("shown", try text(rows[3], "targetId"));
    try eql("shown", try text(rows[3], "parentId"));
    try eql("session_info", try text(rows[4], "type"));
    try eql(try text(rows[3], "id"), try text(rows[4], "parentId"));

    const current = try ctx.read("current.jsonl");
    try not(current, "private-");
    try not(current, "shown-custom-body");
    try has(current, "other branch remains active");
    const empty = try ctx.read("empty.jsonl");
    try not(empty, "private-");
    const empty_rows = try ctx.jsonLines(empty);
    try expect(empty_rows.len == 2);
    try eql("session_info", try text(empty_rows[1], "type"));
    try expect((try field(empty_rows[1], "parentId")) == .null);
    const state = try ctx.pick(replies, "id", "state");
    try expect(state.len == 1);
    try eql("active", try text(try Case.data(state[0]), "leafId"));
    try eql(input, try ctx.read(source));
}

fn pipedHtmlArchiveMarker(ctx: *Case) !void {
    try ctx.env.put("PI_OFFLINE", "1");
    const bom = "\xEF\xBB\xBF";
    const header = "{\"type\":\"header\",\"id\":\"pipe-marker-fixture\",\"cwd\":\".\",\"tipId\":\"inactive\"}\n";
    const body =
        \\{"type":"message","id":"root","role":"user","content":"fictional marked question","timestamp":1704067200000}
        \\{"type":"message","id":"shown","parentId":"root","role":"assistant","content":"fictional selected reply","timestamp":1704067200001}
        \\{"type":"message","id":"inactive","parentId":"root","role":"assistant","content":"fictional inactive reply","timestamp":1704067200002}
        \\
    ;
    const plain = header ++ body;
    const selected = &[_][]const u8{ "--export-html", "-", "-", "--archive-stdin", "--session-leaf", "shown" };
    const before = try ctx.pi(selected, .{ .mock = false, .input = plain });
    const marked = try ctx.pi(selected, .{ .mock = false, .input = bom ++ plain });
    try eql("", marked.stderr);
    try eql(before.stdout, marked.stdout);
    try has(marked.stdout, "fictional selected reply");
    try not(marked.stdout, "fictional inactive reply");
    for ([_][]const u8{ bom ++ bom ++ plain, header ++ bom ++ body }) |invalid| {
        const refused = try ctx.pi(selected, .{ .mock = false, .input = invalid, .success = false });
        try eql("", refused.stdout);
        try expect(refused.term == .exited and refused.term.exited == 1);
    }

    const marked_file = "original-with-marker.jsonl";
    try ctx.write(marked_file, bom ++ plain);
    for ([_][]const []const u8{
        &.{ "--export-jsonl", "-", "-", "--archive-stdin" },
        &.{ "--export-html", "-", "not-written.html", "--archive-stdin" },
        &.{ "--export-html", marked_file, "-" },
    }) |args| {
        const refused = try ctx.pi(args, .{ .mock = false, .input = bom ++ plain, .success = false });
        try eql("", refused.stdout);
        try expect(refused.term == .exited and refused.term.exited == 1);
    }
    try eql(bom ++ plain, try ctx.read(marked_file));
    try expect(!(try ctx.exists("not-written.html")));
    try expect(!(try ctx.exists("-")));
}

fn cliArchiveStdin(ctx: *Case) !void {
    const piped =
        \\{"type":"header","id":"piped-source","cwd":".","tipId":"other"}
        \\{"type":"message","id":"root","role":"user","content":"owned pasted archive"}
        \\{"type":"message","id":"hidden","parentId":"root","role":"custom","display":false,"content":"HIDDEN-STDIN-FIXTURE"}
        \\{"type":"message","id":"chosen","parentId":"hidden","role":"assistant","content":"piped selected answer"}
        \\{"type":"message","id":"other","parentId":"root","role":"assistant","content":"INACTIVE-STDIN-FIXTURE"}
        \\
    ;
    const literal =
        \\{"type":"header","id":"literal-file","cwd":"."}
        \\{"type":"message","id":"only","role":"user","content":"literal dash filename"}
        \\
    ;
    try ctx.write("-", literal);
    try ctx.write("pipe-control.jsonl", piped);
    _ = try ctx.pi(&.{ "--export", "pipe-control.jsonl", "pipe-control.html", "--session-leaf", "chosen" }, .{ .mock = false });
    const piped_html = try ctx.pi(&.{ "--export-html", "-", "-", "--archive-stdin", "--session-leaf", "chosen" }, .{ .mock = false, .input = piped });
    try eql("", piped_html.stderr);
    try eql(try ctx.read("pipe-control.html"), piped_html.stdout);
    const jsonl = try ctx.pi(&.{ "--export-jsonl", "-", "-", "--archive-stdin", "--session-leaf", "chosen", "--export-omit-hidden-custom" }, .{ .mock = false, .input = piped });
    try eql("", jsonl.stderr);
    const rows = try ctx.jsonLines(jsonl.stdout);
    try expect(rows.len == 3);
    try eql("chosen", try text(rows[2], "id"));
    try eql("root", try text(rows[2], "parentId"));
    try has(jsonl.stdout, "piped selected answer");
    try not(jsonl.stdout, "HIDDEN-STDIN-FIXTURE");
    try not(jsonl.stdout, "INACTIVE-STDIN-FIXTURE");
    try not(jsonl.stdout, "literal dash filename");

    const old = try ctx.pi(&.{ "--export-jsonl", "-", "-" }, .{ .mock = false, .input = piped });
    try has(old.stdout, "literal dash filename");
    try not(old.stdout, "piped selected answer");
    for ([_][]const []const u8{
        &.{"--archive-stdin"},
        &.{ "--export-jsonl", "pipe-control.jsonl", "-", "--archive-stdin" },
        &.{ "--export-jsonl", "-", "not-created.jsonl", "extra-out.jsonl", "--archive-stdin" },
        &.{ "--export-html", "-", "-", "--archive-stdin", "--session-leaf", "missing" },
    }) |arguments| {
        const refused = try ctx.pi(arguments, .{ .mock = false, .input = piped, .success = false });
        try eql("", refused.stdout);
    }
    const malformed = try ctx.pi(&.{ "--export-html", "-", "-", "--archive-stdin" }, .{ .mock = false, .input = "{not-json}\n", .success = false });
    try eql("", malformed.stdout);
    try expect(!(try ctx.exists("not-created.jsonl")));
    try eql(literal, try ctx.read("-"));
    try eql(piped, try ctx.read("pipe-control.jsonl"));
}

fn cliArchiveStdinNamedFiles(ctx: *Case) !void {
    const source =
        \\{"type":"header","id":"owned-piped-output","cwd":".","tipId":"inactive"}
        \\{"type":"message","id":"root","role":"user","content":"fictional piped question","timestamp":1704067200000}
        \\{"type":"message","id":"masked","parentId":"root","role":"custom","display":false,"content":"piped hidden body","timestamp":1704067200001,"piZigLabel":"piped hidden bookmark","piZigLabelTimestamp":"2024-01-01T00:00:00.001Z"}
        \\{"type":"message","id":"shown","parentId":"masked","role":"custom","display":true,"content":"piped visible note","timestamp":1704067200002,"piZigLabel":"piped visible bookmark","piZigLabelTimestamp":"2024-01-01T00:00:00.002Z"}
        \\{"type":"message","id":"chosen","parentId":"shown","role":"assistant","content":"piped selected <answer>","timestamp":1704067200003}
        \\{"type":"message","id":"inactive","parentId":"root","role":"assistant","content":"piped inactive answer","timestamp":1704067200004}
        \\
    ;
    const literal =
        \\{"type":"header","id":"owned-dash-file","cwd":"."}
        \\{"type":"message","id":"dash","role":"user","content":"literal dash file control","timestamp":1704067200000}
        \\
    ;
    try ctx.write("-", literal);
    const piped = Case.Run{ .mock = false, .input = source };

    for ([_]struct { option: []const u8, path: []const u8, status: []const u8 }{
        .{ .option = "--export-jsonl", .path = "piped-selected.jsonl", .status = "Exported active branch in Pi v3 format." },
        .{ .option = "--export-html", .path = "piped-selected.htm", .status = "Exported active branch as HTML." },
    }) |format| {
        const from_stdout = try ctx.pi(&.{ "--archive-stdin", format.option, "-", "-", "--session-leaf", "chosen", "--export-omit-hidden-custom" }, piped);
        const from_file = try ctx.pi(&.{ "--archive-stdin", format.option, "-", format.path, "--session-leaf", "chosen", "--export-omit-hidden-custom" }, piped);
        try eql("", from_stdout.stderr);
        try eql("", from_file.stderr);
        try eql(format.status, std.mem.trimEnd(u8, from_file.stdout, "\r\n"));
        const bytes = try ctx.read(format.path);
        // Explicit timestamps and no title guarantee deterministic JSONL too.
        try eql(from_stdout.stdout, bytes);
        try has(bytes, "piped visible note");
        try has(bytes, "piped visible bookmark");
        try not(bytes, "piped hidden");
        try not(bytes, "piped inactive answer");
        try not(bytes, "literal dash file control");
        if (Case.eql(format.option, "--export-jsonl")) {
            const rows = try ctx.jsonLines(bytes);
            try expect(rows.len == 5);
            try eql("shown", try text(rows[2], "id"));
            try eql("root", try text(rows[2], "parentId"));
            try eql("chosen", try text(rows[3], "id"));
            try eql("shown", try text(rows[4], "targetId"));
        } else {
            try expect(std.mem.startsWith(u8, bytes, "<!DOCTYPE html>"));
            try has(bytes, "piped selected &lt;answer&gt;");
        }
        const collision = try ctx.pi(
            &.{ "--archive-stdin", format.option, "-", format.path, "--session-leaf", "inactive" },
            .{ .mock = false, .input = source, .success = false },
        );
        try eql("", collision.stdout);
        try eql(bytes, try ctx.read(format.path));
    }

    // Without omission keep the old HTML placeholder/bookmark, never body.
    const default_html = try ctx.pi(&.{ "--archive-stdin", "--export-html", "-", "piped-default.html", "--session-leaf", "chosen" }, piped);
    try eql("", default_html.stderr);
    const default_bytes = try ctx.read("piped-default.html");
    try has(default_bytes, "[hidden custom message]");
    try has(default_bytes, "piped hidden bookmark");
    try not(default_bytes, "piped hidden body");
    try not(default_bytes, "piped inactive answer");

    const no_opt_in = try ctx.pi(&.{ "--export-jsonl", "-", "literal-out.jsonl" }, piped);
    try eql("", no_opt_in.stderr);
    const literal_output = try ctx.read("literal-out.jsonl");
    try has(literal_output, "literal dash file control");
    try not(literal_output, "fictional piped question");

    for ([_]struct { args: []const []const u8, why: []const u8 }{
        .{ .args = &.{ "--archive-stdin", "--export-jsonl", "-", "not-jsonl.html" }, .why = "ExpectedJsonlPath" },
        .{ .args = &.{ "--archive-stdin", "--export-html", "-", "not-html.jsonl" }, .why = "ExpectedHtmlPath" },
        .{ .args = &.{ "--archive-stdin", "--export-jsonl", "-" }, .why = "ExpectedArchivePipe" },
        .{ .args = &.{ "--archive-stdin", "--export-jsonl", "-", "extra-a.jsonl", "extra-b.jsonl" }, .why = "ExpectedArchivePipe" },
        .{ .args = &.{ "--archive-stdin", "--convert-tree", "-", "tree-out.jsonl" }, .why = "ExpectedArchivePipe" },
        .{ .args = &.{ "--migrate-session", "-", "--write", "migrate-out.jsonl", "--archive-stdin" }, .why = "ExpectedMigrationArguments" },
        .{ .args = &.{ "--archive-stdin", "--export-jsonl", "-", "strict-out.jsonl", "--require-unprojected-jsonl" }, .why = "ExpectedUnprojectedJsonlExport" },
        .{ .args = &.{ "--archive-stdin", "--export-jsonl", "-", "model-list.jsonl", "--list-models" }, .why = "ConflictingExport" },
        .{ .args = &.{ "--archive-stdin", "--export-html", "-", "session-out.html", "--session", "-" }, .why = "ConflictingExport" },
        .{ .args = &.{ "--archive-stdin", "--export", "-", "legacy-out.html" }, .why = "ExpectedArchivePipe" },
        .{ .args = &.{ "--export-html", "-", "no-html-opt-in.html" }, .why = "ExpectedRedirectedHtmlExport" },
    }) |invalid| {
        // The argument refusal must win over any attempt to parse the body.
        const result = try ctx.pi(invalid.args, .{ .mock = false, .input = "{not JSON}\n", .success = false });
        try eql("", result.stdout);
        const diagnostic = try std.fmt.allocPrint(ctx.a, "pi: {s}", .{invalid.why});
        try Case.expectLine(result.stderr, diagnostic);
    }

    for ([_]struct { option: []const u8, malformed: []const u8, missing: []const u8 }{
        .{ .option = "--export-jsonl", .malformed = "malformed.jsonl", .missing = "missing-parent/out.jsonl" },
        .{ .option = "--export-html", .malformed = "malformed.html", .missing = "missing-parent/out.html" },
    }) |format| {
        const malformed = try ctx.pi(
            &.{ "--archive-stdin", format.option, "-", format.malformed },
            .{ .mock = false, .input = "{not JSON}\n", .success = false },
        );
        try eql("", malformed.stdout);
        const missing = try ctx.pi(
            &.{ "--archive-stdin", format.option, "-", format.missing },
            .{ .mock = false, .input = source, .success = false },
        );
        try eql("", missing.stdout);
        try expect(!(try ctx.exists(format.malformed)));
    }

    // One byte over the reader's existing 32 MiB input bound.
    const oversized_input = try ctx.a.alloc(u8, 32 * 1024 * 1024 + 1);
    defer ctx.a.free(oversized_input);
    @memset(oversized_input, ' ');
    const oversized = try ctx.pi(
        &.{ "--archive-stdin", "--export-jsonl", "-", "oversized.jsonl" },
        .{ .mock = false, .input = oversized_input, .success = false },
    );
    try eql("", oversized.stdout);
    try Case.expectLine(oversized.stderr, "pi: SessionTooLarge");
    for ([_][]const u8{
        "not-jsonl.html",   "not-html.jsonl",    "extra-a.jsonl",       "extra-b.jsonl",
        "tree-out.jsonl",   "migrate-out.jsonl", "strict-out.jsonl",    "model-list.jsonl",
        "session-out.html", "legacy-out.html",   "no-html-opt-in.html", "missing-parent",
        "oversized.jsonl",
    }) |path| try expect(!(try ctx.exists(path)));
    try eql(literal, try ctx.read("-"));
    try expect((try ctx.sessionFiles()).len == 0);
}

fn cliArchiveRejectsNonancestralEdits(ctx: *Case) !void {
    const source = "pi-edit-lineage.jsonl";
    const input =
        \\{"type":"session","version":3,"id":"edit-lineage","cwd":"."}
        \\{"type":"message","id":"cut","parentId":null,"message":{"role":"user","content":"old-collapsed-text"}}
        \\{"type":"message","id":"sibling","parentId":"cut","message":{"role":"assistant","content":"sibling-only-text"}}
        \\{"type":"context_edit","id":"sibling-edit","parentId":"sibling","targetId":"not-in-source","replacement":{"content":"sibling-edit-text"}}
        \\{"type":"message","id":"kept","parentId":"cut","message":{"role":"user","content":"old-kept-text"}}
        \\{"type":"compaction","id":"checkpoint","parentId":"kept","firstKeptEntryId":"kept","summary":"retained checkpoint"}
        \\{"type":"context_edit","id":"edit-cut","parentId":"checkpoint","targetId":"cut","replacement":{"content":"replacement-to-stay-cut"}}
        \\{"type":"context_edit","id":"edit-kept","parentId":"edit-cut","targetId":"kept","replacement":{"content":[{"type":"text","text":"revised retained prompt"}]}}
        \\{"type":"message","id":"tail","parentId":"edit-kept","message":{"role":"assistant","content":"selected response"}}
        \\
    ;
    try ctx.write(source, input);
    const from_file = try ctx.pi(&.{ "--export-jsonl", source, "-", "--session-leaf", "tail" }, .{ .mock = false });
    const from_pipe = try ctx.pi(&.{ "--export-jsonl", "-", "-", "--archive-stdin", "--session-leaf", "tail" }, .{ .mock = false, .input = input });
    try eql("", from_file.stderr);
    try eql("", from_pipe.stderr);
    const ids = [_][]const u8{ "checkpoint", "kept", "tail" };
    const roles = [_][]const u8{ "user", "user", "assistant" };
    const bodies = [_][]const u8{ "[Compaction summary]\nretained checkpoint", "revised retained prompt", "selected response" };
    for ([_][]const u8{ from_file.stdout, from_pipe.stdout }) |archive| {
        const rows = try ctx.jsonLines(archive);
        try expect(rows.len == 4);
        try eql("session", try text(rows[0], "type"));
        try eql("edit-lineage", try text(rows[0], "id"));
        try expect(try num(rows[0], "version") == 3);
        for (rows[1..], ids, roles, bodies, 0..) |row, id, role, body, pos| {
            try eql("message", try text(row, "type"));
            try eql(id, try text(row, "id"));
            if (pos == 0) {
                try expect((try field(row, "parentId")) == .null);
            } else {
                try eql(ids[pos - 1], try text(row, "parentId"));
            }
            const message = try field(row, "message");
            try eql(role, try text(message, "role"));
            try expect(try Case.count(message, "content") == 1);
            const block = try Case.at(try field(message, "content"), 0);
            try eql("text", try text(block, "type"));
            try eql(body, try text(block, "text"));
        }
        for ([_][]const u8{ "old-collapsed-text", "sibling-only-text", "sibling-edit-text", "old-kept-text", "replacement-to-stay-cut" }) |omitted| {
            try not(archive, omitted);
        }
    }

    const Reject = struct {
        target: []const u8,
        leaf: []const u8 = "bad-edit",
        next_row: []const u8 = "",
        replacement: []const u8 = "{\"content\":\"not projected\"}",
    };
    const rogue_source = "pi-edit-refused-input.jsonl";
    const untouched = "pi-edit-refused-output.jsonl";
    for ([_]Reject{
        .{ .target = "sibling" },
        .{ .target = "not-in-source" },
        .{ .target = "bad-edit" },
        .{
            .target = "later",
            .leaf = "later",
            .next_row = "{\"type\":\"message\",\"id\":\"later\",\"parentId\":\"bad-edit\",\"message\":{\"role\":\"user\",\"content\":\"future row\"}}\n",
        },
        .{ .target = "kept", .replacement = "{\"content\":false}" },
    }) |variant| {
        const rejected_input = try std.mem.concat(ctx.a, u8, &.{
            input,
            "{\"type\":\"context_edit\",\"id\":\"bad-edit\",\"parentId\":\"tail\",\"targetId\":\"",
            variant.target,
            "\",\"replacement\":",
            variant.replacement,
            "}\n",
            variant.next_row,
        });
        try ctx.write(rogue_source, rejected_input);
        const file_stdout = try ctx.pi(&.{ "--export-jsonl", rogue_source, "-", "--session-leaf", variant.leaf }, .{ .mock = false, .success = false });
        const piped = try ctx.pi(&.{ "--export-jsonl", "-", "-", "--archive-stdin", "--session-leaf", variant.leaf }, .{ .mock = false, .input = rejected_input, .success = false });
        const file_output = try ctx.pi(&.{ "--export-jsonl", rogue_source, untouched, "--session-leaf", variant.leaf }, .{ .mock = false, .success = false });
        for ([_][]const u8{ file_stdout.stdout, piped.stdout, file_output.stdout }) |stdout| try eql("", stdout);
        for ([_][]const u8{ file_stdout.stderr, piped.stderr, file_output.stderr }) |stderr| try Case.expectLine(stderr, "pi: InvalidSession");
        try expect(!(try ctx.exists(untouched)));
        try eql(rejected_input, try ctx.read(rogue_source));
    }
    try expect(!(try ctx.exists("-")));
    try eql(input, try ctx.read(source));
    try expect((try ctx.sessionFiles()).len == 0);
}

fn cliHtmlStdout(ctx: *Case) !void {
    const source = "html-pipe-source.jsonl";
    const input =
        \\{"type":"header","id":"html-pipe-source","cwd":".","tipId":"other"}
        \\{"type":"message","id":"q","role":"user","content":"shared HTML question"}
        \\{"type":"message","id":"hidden","parentId":"q","role":"custom","display":false,"content":"HIDDEN-HTML-PIPE-FIXTURE"}
        \\{"type":"message","id":"chosen","parentId":"hidden","role":"assistant","content":"selected HTML <script>payload</script>"}
        \\{"type":"message","id":"other","parentId":"q","role":"assistant","content":"OTHER-HTML-PIPE-FIXTURE"}
        \\
    ;
    try ctx.write(source, input);
    _ = try ctx.pi(&.{ "--export", source, "control.htm", "--session-leaf", "chosen", "--offline" }, .{ .mock = false });
    const data = try ctx.pi(&.{ "--export-html", source, "-", "--session-leaf", "chosen", "--offline" }, .{ .mock = false });
    try eql("", data.stderr);
    try eql(try ctx.read("control.htm"), data.stdout);
    try expect(std.mem.startsWith(u8, data.stdout, "<!DOCTYPE html>"));
    try has(data.stdout, "Content-Security-Policy");
    try has(data.stdout, "selected HTML");
    try has(data.stdout, "&lt;script&gt;");
    try has(data.stdout, "[hidden custom message]");
    try not(data.stdout, "<script>");
    try not(data.stdout, "HIDDEN-HTML-PIPE-FIXTURE");
    try not(data.stdout, "OTHER-HTML-PIPE-FIXTURE");
    try not(data.stdout, "Exported to:");

    for ([_][]const []const u8{
        &.{ "--export-html", source },
        &.{ "--export-html", source, "not-created.html" },
        &.{ "--export-html", source, "-", "--session-leaf", "missing" },
        &.{ "--export-html", source, "-", "--mode", "rpc" },
        &.{ "--export-html", source, "-", "-p" },
    }) |arguments| {
        const refused = try ctx.pi(arguments, .{ .mock = false, .success = false });
        try eql("", refused.stdout);
    }
    try expect(!(try ctx.exists("not-created.html")));
    try expect(!(try ctx.exists("-")));
    try eql(input, try ctx.read(source));
}

fn cliHtmlIndentedFences(ctx: *Case) !void {
    const archive = "owned-fence-stdout-source.jsonl";
    const input =
        \\{"type":"header","id":"confined-fences-stdout","cwd":".","tipId":"off-view-fence-row"}
        \\{"type":"message","id":"user-fence-row","parentId":null,"role":"user","content":"  ~~~user\n<user-plain>\n  ~~~"}
        \\{"type":"message","id":"off-view-fence-row","parentId":"user-fence-row","role":"assistant","content":" ```off\n<inactive-fence-marker>\n   ```"}
        \\{"type":"message","id":"private-fence-row","parentId":"user-fence-row","role":"custom","content":"   ~~~hide\n<hidden-fence-marker>\n ~~~","display":false,"piZigLabel":"private fixture bookmark"}
        \\{"type":"message","id":"four-space-fence-row","parentId":"private-fence-row","role":"assistant","content":"four prefix\n    ~~~text\n<four-plain>\n    ~~~\nend"}
        \\{"type":"message","id":"unclosed-fence-row","parentId":"four-space-fence-row","role":"assistant","content":"unclosed prefix\n   ```zig\n<unclosed-plain>\n    ```\n"}
        \\{"type":"message","id":"legacy-fence-row","parentId":"unclosed-fence-row","role":"assistant","content":"old before\n~~~zig\n <legacy>&\n~~~ \t\nold after"}
        \\{"type":"message","id":"answer-fence-row","parentId":"legacy-fence-row","role":"assistant","content":"new before\n ```zig<&>\r\n  <chosen>&\"'\r\n   ```` \t\r\nnew after"}
        \\
    ;
    try ctx.write(archive, input);
    const original = try ctx.read(archive);
    try eql(input, original);

    const ordinary = try ctx.pi(
        &.{ "--export-html", "-", "-", "--archive-stdin", "--session-leaf", "answer-fence-row", "--offline" },
        .{ .mock = false, .input = original },
    );
    const filtered = try ctx.pi(
        &.{ "--export-html", "-", "-", "--archive-stdin", "--session-leaf", "answer-fence-row", "--export-omit-hidden-custom", "--offline" },
        .{ .mock = false, .input = original },
    );
    try expect(ordinary.term == .exited and ordinary.term.exited == 0);
    try expect(filtered.term == .exited and filtered.term.exited == 0);
    try eql("", ordinary.stderr);
    try eql("", filtered.stderr);
    for ([_][]const u8{ ordinary.stdout, filtered.stdout }) |document| {
        try expect(std.mem.startsWith(u8, document, "<!DOCTYPE html>"));
        try expect(std.mem.endsWith(u8, document, "</body></html>\n"));
        try has(document, "Content-Security-Policy");
        try expect(std.mem.count(u8, document, "<pre class=\"code\"><code>") == 2);
        try expect(std.mem.count(u8, document, "</code></pre>") == 2);
        for ([_][]const u8{
            "<pre>  ~~~user\n&lt;user-plain&gt;\n  ~~~</pre>",
            "<pre>four prefix\n    ~~~text\n&lt;four-plain&gt;\n    ~~~\nend</pre>",
            "<pre>unclosed prefix\n   ```zig\n&lt;unclosed-plain&gt;\n    ```\n</pre>",
            "<pre>old before\n</pre><pre class=\"code\"><code>~~~zig\n &lt;legacy&gt;&amp;\n~~~ \t\n</code></pre><pre>old after</pre>",
            "<pre>new before\n</pre><pre class=\"code\"><code> ```zig&lt;&amp;&gt;\r\n  &lt;chosen&gt;&amp;&quot;&#39;\r\n   ```` \t\r\n</code></pre><pre>new after</pre>",
        }) |fragment| try has(document, fragment);
        for ([_][]const u8{
            "<chosen>",
            "<legacy>",
            "<user-plain>",
            "<four-plain>",
            "<unclosed-plain>",
            "off-view-fence-row",
            "inactive-fence-marker",
            "hidden-fence-marker",
            "Exported to:",
        }) |omitted| try not(document, omitted);
    }

    try has(ordinary.stdout, "<dt>Context entries</dt><dd>6</dd>");
    try has(ordinary.stdout, "private-fence-row");
    try has(ordinary.stdout, "<pre>[hidden custom message]</pre>");
    try has(filtered.stdout, "<dt>Context entries</dt><dd>5</dd>");
    try not(filtered.stdout, "private-fence-row");
    try not(filtered.stdout, "private fixture bookmark");
    try not(filtered.stdout, "[hidden custom message]");
    try eql(input, original);
    try eql(input, try ctx.read(archive));
    try expect(!(try ctx.exists("-")));
    try expect((try ctx.sessionFiles()).len == 0);
}

fn htmlBacktickInfo(ctx: *Case) !void {
    const source = "owned-fence-info.jsonl";
    const cli_path = "owned-fence-info-cli.html";
    const rpc_path = "owned-fence-info-rpc.html";
    // Keep the malformed block last so its would-be closer exercises the
    // ordinary unmatched-indented fallback without spanning another block.
    const input =
        \\{"type":"header","id":"fence-info-fixture","cwd":".","name":"Fictional fence info","tipId":"answer"}
        \\{"type":"message","id":"answer","parentId":null,"role":"assistant","content":"```zig\n<ordinary-fence-kept>&\n```\n  ~~~~tilde`info\r\n<tilde-info-kept>&\r\n ~~~~ \t\r\n  ```zig`info\r\n<malformed-info-literal>&\"'\r\n ``` \t\r\n"}
        \\
    ;
    try ctx.write(source, input);
    try expect(!(try ctx.exists(cli_path)) and !(try ctx.exists(rpc_path)));
    const cli = try ctx.pi(&.{ "--export", source, cli_path, "--offline", "--no-tools", "--no-mcp", "--no-approve" }, .{ .mock = false });
    try eql("Exported to: " ++ cli_path ++ "\n", cli.stdout);
    try eql("", cli.stderr);

    try ctx.answers(&.{});
    const replies = try ctx.rpc(
        "{\"type\":\"export_html\",\"id\":\"info\",\"outputPath\":\"" ++ rpc_path ++ "\"}\n",
        &.{ "--session", source, "--no-tools", "--no-mcp", "--no-approve" },
    );
    try expect(replies.len == 1);
    try ctx.expectJson("{\"type\":\"response\",\"id\":\"info\",\"command\":\"export_html\",\"success\":true,\"data\":{\"path\":\"" ++ rpc_path ++ "\"}}", replies[0]);

    const cli_document = try ctx.read(cli_path);
    const rpc_document = try ctx.read(rpc_path);
    try eql(cli_document, rpc_document);
    try expect(std.mem.startsWith(u8, cli_document, "<!DOCTYPE html>"));
    try expect(std.mem.endsWith(u8, cli_document, "</body></html>\n"));
    try has(cli_document, "<pre class=\"code\"><code>```zig\n&lt;ordinary-fence-kept&gt;&amp;\n```\n</code></pre>" ++
        "<pre class=\"code\"><code>  ~~~~tilde`info\r\n&lt;tilde-info-kept&gt;&amp;\r\n ~~~~ \t\r\n</code></pre>" ++
        "<pre>  ```zig`info\r\n&lt;malformed-info-literal&gt;&amp;&quot;&#39;\r\n ``` \t\r\n</pre>");
    try expect(std.mem.count(u8, cli_document, "<pre class=\"code\"><code>") == 2);
    try expect(std.mem.count(u8, cli_document, "</code></pre>") == 2);
    try not(cli_document, "<malformed-info-literal>");
    try eql(input, try ctx.read(source));
    try expect((try ctx.sessionFiles()).len == 0);
}

fn cliHtmlOmitHidden(ctx: *Case) !void {
    const source = "owned-html-hide.jsonl";
    const input =
        \\{"type":"header","id":"owned-html-hide","cwd":".","tipId":"other"}
        \\{"type":"message","id":"q","role":"user","content":"shared HTML question"}
        \\{"type":"message","id":"private-row-id","parentId":"q","role":"custom","display":false,"content":"private row contents","piZigLabel":"private bookmark caption"}
        \\{"type":"message","id":"shown","parentId":"private-row-id","role":"custom","display":true,"content":"shown custom text","piZigLabel":"shown bookmark caption"}
        \\{"type":"message","id":"chosen","parentId":"shown","role":"assistant","content":"retained answer <content>"}
        \\{"type":"message","id":"other","parentId":"q","role":"assistant","content":"outside selected branch"}
        \\
    ;
    try ctx.write(source, input);
    const ordinary = try ctx.pi(&.{ "--export-html", source, "-", "--session-leaf", "chosen", "--offline" }, .{ .mock = false });
    try has(ordinary.stdout, "<dd>4</dd>");
    try has(ordinary.stdout, "private-row-id");
    try has(ordinary.stdout, "private bookmark caption");
    try has(ordinary.stdout, "[hidden custom message]");
    try not(ordinary.stdout, "private row contents");

    const filtered = try ctx.pi(&.{ "--export-html", source, "-", "--session-leaf", "chosen", "--export-omit-hidden-custom", "--offline" }, .{ .mock = false });
    try eql("", filtered.stderr);
    try expect(std.mem.startsWith(u8, filtered.stdout, "<!DOCTYPE html>"));
    try has(filtered.stdout, "<dt>Context entries</dt><dd>3</dd>");
    try has(filtered.stdout, "href=\"#entry-3\">Latest entry");
    try has(filtered.stdout, "href=\"#entry-2\">shown bookmark caption</a>");
    try has(filtered.stdout, "retained answer &lt;content&gt;");
    try has(filtered.stdout, "shown custom text");
    try not(filtered.stdout, "entry-4");
    try not(filtered.stdout, "private-row-id");
    try not(filtered.stdout, "private bookmark caption");
    try not(filtered.stdout, "private row contents");
    try not(filtered.stdout, "[hidden custom message]");
    try not(filtered.stdout, "outside selected branch");
    try not(filtered.stdout, "Exported to:");

    const filtered_piped = try ctx.pi(
        &.{ "--export-html", "-", "-", "--archive-stdin", "--session-leaf", "chosen", "--export-omit-hidden-custom", "--offline" },
        .{ .mock = false, .input = input },
    );
    try eql("", filtered_piped.stderr);
    try eql(filtered.stdout, filtered_piped.stdout);
    try expect(!(try ctx.exists("-")));
    try eql(input, try ctx.read(source));
}

fn cliJsonlStdout(ctx: *Case) !void {
    const source = "pipe-source.jsonl";
    const input =
        \\{"type":"header","id":"pipe-source","cwd":".","tipId":"sibling"}
        \\{"type":"message","id":"question","role":"user","content":"shared stdout prompt"}
        \\{"type":"message","id":"secret","parentId":"question","role":"custom","display":false,"content":"private stdout fixture"}
        \\{"type":"message","id":"chosen","parentId":"secret","role":"assistant","content":"chosen stdout reply"}
        \\{"type":"message","id":"sibling","parentId":"question","role":"assistant","content":"other stdout branch"}
        \\
    ;
    try ctx.write(source, input);
    const legacy = try ctx.pi(&.{ "--export-jsonl", source, "-", "--session-leaf", "chosen", "--offline" }, .{ .mock = false });
    try eql("", legacy.stderr);
    try has(legacy.stdout, "private stdout fixture");
    try not(legacy.stdout, "other stdout branch");
    try expect((try ctx.jsonLines(legacy.stdout)).len == 4);

    const redacted = try ctx.pi(&.{ "--export-jsonl", source, "-", "--session-leaf", "chosen", "--export-omit-hidden-custom", "--offline" }, .{ .mock = false });
    try eql("", redacted.stderr);
    try expect(std.mem.endsWith(u8, redacted.stdout, "\n"));
    const rows = try ctx.jsonLines(redacted.stdout);
    try expect(rows.len == 3);
    try eql("session", try text(rows[0], "type"));
    try expect(try num(rows[0], "version") == 3);
    try eql("chosen", try text(rows[2], "id"));
    try eql("question", try text(rows[2], "parentId"));
    try has(redacted.stdout, "chosen stdout reply");
    try not(redacted.stdout, "private stdout fixture");
    try not(redacted.stdout, "other stdout branch");
    const forbidden = try ctx.pi(&.{ "--convert-tree", source, "-", "--offline" }, .{ .mock = false, .success = false });
    try eql("", forbidden.stdout);
    try expect(!(try ctx.exists("-")));
    try eql(input, try ctx.read(source));
}

fn cliJsonlUnprojectedActive(ctx: *Case) !void {
    const require = "--require-unprojected-jsonl";
    const source = "owned-current-ancestry.jsonl";
    const legacy_path = "owned-old-current-exchange.jsonl";
    const strict_path = "owned-checked-current-exchange.jsonl";
    const absent_path = "owned-no-projected-output.jsonl";
    const held_path = "owned-untouched-destination.jsonl";
    const held_bytes = "fictional existing destination bytes\n";
    const prefix = "{\"type\":\"header\",\"id\":\"owned-projection-choice\",\"cwd\":\".\",\"tipId\":\"";
    const records =
        \\{"type":"message","id":"root","parentId":null,"role":"user","content":"owned question","timestamp":1709164800012}
        \\{"type":"message","id":"current","parentId":"root","role":"assistant","content":"owned selected answer","timestamp":1709164800013}
        \\{"type":"message","id":"summary","parentId":"root","role":"user","content":"owned summary marker","piZigEntryKind":"summary","timestamp":1709164800014}
        \\{"type":"message","id":"replay","parentId":"root","role":"assistant","content":"owned replay marker","piZigEntryKind":"replay","timestamp":1709164800015}
        \\{"type":"message","id":"reset","parentId":"root","role":"assistant","content":"owned reset marker","piZigContextReset":true,"timestamp":1709164800016}
        \\
    ;
    const current = try std.mem.concat(ctx.a, u8, &.{ prefix, "current", "\"}\n", records });
    try ctx.write(source, current);
    const ordinary = try ctx.pi(&.{ "--export-jsonl", source, "-", "--offline" }, .{ .mock = false });
    const checked = try ctx.pi(&.{ "--export-jsonl", source, "-", require, "--offline" }, .{ .mock = false });
    try eql("", ordinary.stderr);
    try eql("", checked.stderr);
    try eql(ordinary.stdout, checked.stdout);
    try expect(std.mem.endsWith(u8, checked.stdout, "\n"));
    const rows = try ctx.jsonLines(checked.stdout);
    try expect(rows.len == 3);
    try eql("session", try text(rows[0], "type"));
    try expect(try num(rows[0], "version") == 3);
    try eql("root", try text(rows[1], "id"));
    try eql("current", try text(rows[2], "id"));
    try eql("root", try text(rows[2], "parentId"));
    try expect(!try Case.truth(try field(rows[2], "message"), "piZigUsageKnown"));
    for ([_][]const u8{ "owned summary marker", "owned replay marker", "owned reset marker" }) |marker|
        try not(checked.stdout, marker);

    const ordinary_file = try ctx.pi(&.{ "--export-jsonl", source, legacy_path, "--offline" }, .{ .mock = false });
    const checked_file = try ctx.pi(&.{ "--export-jsonl", source, strict_path, require, "--offline" }, .{ .mock = false });
    try eql("", ordinary_file.stderr);
    try eql("", checked_file.stderr);
    try eql(ordinary_file.stdout, checked_file.stdout);
    try Case.expectLine(checked_file.stdout, "Exported active branch in Pi v3 format.");
    try eql(checked.stdout, try ctx.read(legacy_path));
    try eql(checked.stdout, try ctx.read(strict_path));
    const duplicate = try ctx.pi(&.{ "--export-jsonl", source, strict_path, require, "--offline" }, .{ .mock = false, .success = false });
    try eql("", duplicate.stdout);
    try eql(checked.stdout, try ctx.read(strict_path));
    try eql(current, try ctx.read(source));

    const leaf = try ctx.pi(&.{ "--export-jsonl", source, "-", require, "--session-leaf", "replay", "--offline" }, .{ .mock = false, .success = false });
    try eql("", leaf.stdout);
    try Case.expectLine(leaf.stderr, "pi: ExpectedUnprojectedJsonlExport");
    const old_leaf = try ctx.pi(&.{ "--export-jsonl", source, "-", "--session-leaf", "replay", "--offline" }, .{ .mock = false });
    try has(old_leaf.stdout, "owned replay marker");
    try not(old_leaf.stdout, "owned selected answer");

    try ctx.write(held_path, held_bytes);
    for ([_][]const u8{ "summary", "replay", "reset" }, 0..) |tip, index| {
        const selected = try std.mem.concat(ctx.a, u8, &.{ prefix, tip, "\"}\n", records });
        try ctx.write(source, selected);
        const refused_stream = try ctx.pi(&.{ "--export-jsonl", source, "-", require, "--offline" }, .{ .mock = false, .success = false });
        const refused_file = try ctx.pi(&.{ "--export-jsonl", source, if (index == 0) absent_path else held_path, require, "--offline" }, .{
            .mock = false,
            .success = false,
        });
        try eql("", refused_stream.stdout);
        try eql("", refused_file.stdout);
        try Case.expectLine(refused_stream.stderr, "pi: ActiveArchiveRequiresProjection");
        try Case.expectLine(refused_file.stderr, "pi: ActiveArchiveRequiresProjection");
        if (index == 0) {
            const old_projection = try ctx.pi(&.{ "--export-jsonl", source, "-", "--offline" }, .{ .mock = false });
            const projected = try ctx.jsonLines(old_projection.stdout);
            try expect(projected.len == 3);
            try eql("message", try text(projected[2], "type"));
            try eql("summary", try text(projected[2], "id"));
            try expect(try Case.truth(try field(projected[2], "message"), "piZigContextReset"));
        }
        try expect(!try ctx.exists(absent_path));
        try eql(held_bytes, try ctx.read(held_path));
        try eql(selected, try ctx.read(source));
    }

    const imported =
        \\{"type":"session","version":3,"id":"owned-import","cwd":"."}
        \\{"type":"message","id":"one","parentId":null,"message":{"role":"user","content":"owned imported ordinary row"}}
        \\
    ;
    try ctx.write(source, imported);
    const refused_import = try ctx.pi(&.{ "--export-jsonl", source, "-", require, "--offline" }, .{ .mock = false, .success = false });
    try eql("", refused_import.stdout);
    try Case.expectLine(refused_import.stderr, "pi: UnprojectedNativeArchiveRequired");
    try eql(imported, try ctx.read(source));
    try eql(held_bytes, try ctx.read(held_path));
    try expect(!try ctx.exists(absent_path));
    try expect((try ctx.sessionFiles()).len == 0);
}

fn cliJsonlUnprojectedEntry(ctx: *Case) !void {
    const require = "--require-unprojected-jsonl";
    const pick = "--unprojected-entry";
    const source = "owned-physical-entry.jsonl";
    const dest = "owned-exact-native-ancestry.jsonl";
    const absent = "owned-no-selected-projection.jsonl";
    const input =
        \\{"type":"header","id":"owned-physical-tree","cwd":".","tipId":"after-replay"}
        \\{"type":"message","id":"root","parentId":null,"role":"user","content":"fictional shared question","timestamp":1709164800012}
        \\{"type":"message","id":"ordinary","parentId":"root","role":"assistant","content":"fictional ordinary answer","timestamp":1709164800013}
        \\{"type":"message","id":"summary","parentId":"root","role":"user","content":"fictional summary","piZigEntryKind":"summary","timestamp":1709164800014}
        \\{"type":"message","id":"replay","parentId":"root","role":"assistant","content":"fictional replay","piZigEntryKind":"replay","timestamp":1709164800015}
        \\{"type":"message","id":"after-replay","parentId":"replay","role":"user","content":"fictional physical descendant","timestamp":1709164800016}
        \\{"type":"message","id":"reset","parentId":"root","role":"assistant","content":"fictional reset","piZigContextReset":true,"timestamp":1709164800017}
        \\
    ;
    try ctx.write(source, input);
    const active = try ctx.pi(&.{ "--export-jsonl", source, "-", require, "--offline" }, .{ .mock = false, .success = false });
    try eql("", active.stdout);
    try Case.expectLine(active.stderr, "pi: ActiveArchiveRequiresProjection");

    const checked = try ctx.pi(&.{ "--export-jsonl", source, "-", require, pick, "ordinary", "--offline" }, .{ .mock = false });
    const ordinary = try ctx.pi(&.{ "--export-jsonl", source, "-", "--session-leaf", "ordinary", "--offline" }, .{ .mock = false });
    try eql("", checked.stderr);
    try eql(ordinary.stdout, checked.stdout);
    try expect(std.mem.endsWith(u8, checked.stdout, "\n"));
    const rows = try ctx.jsonLines(checked.stdout);
    try expect(rows.len == 3);
    try eql("session", try text(rows[0], "type"));
    try expect(try num(rows[0], "version") == 3);
    try eql("root", try text(rows[1], "id"));
    try eql("ordinary", try text(rows[2], "id"));
    try eql("root", try text(rows[2], "parentId"));
    try has(checked.stdout, "fictional ordinary answer");
    for ([_][]const u8{ "fictional summary", "fictional replay", "fictional physical descendant", "fictional reset" }) |marker|
        try not(checked.stdout, marker);

    const written = try ctx.pi(&.{ "--export-jsonl", source, dest, require, pick, "ordinary", "--offline" }, .{ .mock = false });
    try eql("", written.stderr);
    try Case.expectLine(written.stdout, "Exported selected ancestry in Pi v3 format.");
    try eql(checked.stdout, try ctx.read(dest));
    const collision = try ctx.pi(&.{ "--export-jsonl", source, dest, require, pick, "root", "--offline" }, .{ .mock = false, .success = false });
    try eql("", collision.stdout);
    try eql(checked.stdout, try ctx.read(dest));

    for ([_][]const u8{ "summary", "replay", "after-replay", "reset" }) |selected| {
        const refused = try ctx.pi(&.{ "--export-jsonl", source, absent, require, pick, selected, "--offline" }, .{ .mock = false, .success = false });
        try eql("", refused.stdout);
        try Case.expectLine(refused.stderr, "pi: ActiveArchiveRequiresProjection");
        try expect(!try ctx.exists(absent));
    }
    const missing = try ctx.pi(&.{ "--export-jsonl", source, "-", require, pick, "ord", "--offline" }, .{ .mock = false, .success = false });
    try eql("", missing.stdout);
    try Case.expectLine(missing.stderr, "pi: UnknownEntry");
    const no_require = try ctx.pi(&.{ "--export-jsonl", "never-opened-input.jsonl", "-", pick, "ordinary", "--offline" }, .{ .mock = false, .success = false });
    try eql("", no_require.stdout);
    try Case.expectLine(no_require.stderr, "pi: ExpectedUnprojectedJsonlExport");
    try eql(input, try ctx.read(source));
    try eql(checked.stdout, try ctx.read(dest));
    try expect(!try ctx.exists(absent));
}

fn cliJsonlOmitHidden(ctx: *Case) !void {
    const source = "owned CLI archive.jsonl";
    const input =
        \\{"type":"header","id":"offline-cli-redact","name":"Owned CLI title","cwd":".","tipId":"active"}
        \\{"type":"message","id":"initial","role":"user","content":"shared CLI question"}
        \\{"type":"message","id":"omitted","parentId":"initial","role":"custom","display":false,"content":"hidden CLI custom","piZigLabel":"hidden CLI bookmark"}
        \\{"type":"message","id":"chosen","parentId":"omitted","role":"assistant","content":"requested CLI branch","piZigLabel":"preserved CLI bookmark"}
        \\{"type":"message","id":"active","parentId":"initial","role":"assistant","content":"off-branch CLI body"}
        \\
    ;
    try ctx.write(source, input);
    _ = try ctx.pi(&.{ "--export-jsonl", source, "ordinary.jsonl", "--session-leaf", "chosen" }, .{ .mock = false });
    const ordinary = try ctx.read("ordinary.jsonl");
    try has(ordinary, "hidden CLI custom");
    try has(ordinary, "hidden CLI bookmark");
    _ = try ctx.pi(&.{ "--export-jsonl", source, "visible.jsonl", "--session-leaf", "chosen", "--export-omit-hidden-custom" }, .{ .mock = false });
    const filtered = try ctx.read("visible.jsonl");
    try has(filtered, "requested CLI branch");
    try has(filtered, "preserved CLI bookmark");
    try not(filtered, "hidden CLI");
    try not(filtered, "off-branch CLI body");
    const rows = try ctx.jsonLines(filtered);
    try expect(rows.len == 5);
    try eql("initial", try text(rows[2], "parentId"));
    try eql("chosen", try text(rows[3], "targetId"));

    // The convenience command accepts the same privacy projection only when
    // a JSONL destination is explicit, in both existing selection styles.
    const saved = try ctx.path(source);
    _ = try ctx.pi(&.{ "--export", source, "visible-by-path.JSONL", "--session-leaf", "chosen", "--export-omit-hidden-custom" }, .{ .mock = false });
    _ = try ctx.pi(&.{ "--session", saved, "--export", "visible-by-selector.jsonl", "--session-leaf", "chosen", "--export-omit-hidden-custom" }, .{ .mock = false });
    for ([_][]const u8{ "visible-by-path.JSONL", "visible-by-selector.jsonl" }) |path| {
        const via_export = try ctx.read(path);
        for ([_][]const u8{ "requested CLI branch", "preserved CLI bookmark" }) |marker| try has(via_export, marker);
        for ([_][]const u8{ "hidden CLI", "off-branch CLI body" }) |marker| try not(via_export, marker);
        const projected = try ctx.jsonLines(via_export);
        try expect(projected.len == 5);
        try eql("initial", try text(projected[2], "parentId"));
        try eql("chosen", try text(projected[3], "targetId"));
    }
    const before = try ctx.read("visible-by-selector.jsonl");
    const held = try ctx.pi(&.{ "--session", saved, "--export", "visible-by-selector.jsonl", "--export-omit-hidden-custom" }, .{ .mock = false, .success = false });
    try expect(held.term == .exited and held.term.exited != 0);
    try eql(before, try ctx.read("visible-by-selector.jsonl"));
    const inferred = try ctx.pi(&.{ "--export", source, "--export-omit-hidden-custom" }, .{ .mock = false, .success = false });
    const ambiguous = try ctx.pi(&.{ "--session", saved, "--export", "ambiguous.jsonl", "an extra positional", "--export-omit-hidden-custom" }, .{ .mock = false, .success = false });
    try has(inferred.stderr, "ExpectedSingleBranchJsonlExport");
    try has(ambiguous.stderr, "ExpectedSingleBranchJsonlExport");
    try expect(!(try ctx.exists("ambiguous.jsonl")));

    _ = try ctx.pi(&.{ "--export-jsonl", source, "visible.jsonl", "--export-omit-hidden-custom" }, .{ .mock = false, .success = false });
    try eql(filtered, try ctx.read("visible.jsonl"));
    const denied_html = try ctx.pi(&.{ "--export", source, "invalid.html", "--export-omit-hidden-custom", "--offline" }, .{ .mock = false, .success = false });
    const tree = try ctx.pi(&.{ "--convert-tree", source, "invalid-tree.jsonl", "--export-omit-hidden-custom", "--offline" }, .{ .mock = false, .success = false });
    try has(denied_html.stderr, "ExpectedSingleBranchJsonlExport");
    try has(tree.stderr, "ExpectedSingleBranchJsonlExport");
    try expect(!(try ctx.exists("invalid.html")));
    try expect(!(try ctx.exists("invalid-tree.jsonl")));
    try eql(input, try ctx.read(source));
}
