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
    .{ "test_export_input_typos_cannot_trigger_provider_calls", typos },
    .{ "test_interactive_session_stats_and_export_auto_format", interactive },
    .{ "test_rpc_exports_recorded_cost_and_model_changes", rpcCost },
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
