//! Pinned text-view behavior, independently generated line windows, and
//! consistency across compact JSON, RPC metadata and persisted sessions.
const std = @import("std");
const Case = @import("case.zig");
const tool = @import("tool_cases.zig");
const cmd = @import("edit_cases.zig").args;
const rpcResults = @import("search_cases.zig").rpcToolResults;
const Io = std.Io;

const Json = Case.Json;
const Call = tool.Call;
const expect = std.testing.expect;
const eql = std.testing.expectEqualStrings;
const expectEq = std.testing.expectEqual;
const text = Case.text;
const field = Case.field;
const at = Case.at;
const num = Case.number;
const truth = Case.truth;
const has = Case.contains;
const not = Case.absent;

pub const cases = .{
    .{ "test_read_notices_offsets_and_cap_details_from_pinned_pi_examples", notices },
    .{ "test_read_chunk_boundaries_crlf_final_empty_line_and_tiny_window", boundaries },
    .{ "test_read_ranges_match_independent_split_and_slice", windows },
    .{ "test_very_large_read_stops_at_window_without_guessing_totals", sparse },
    .{ "test_successful_rpc_text_reads_have_structured_output_only_on_the_tool_event", rpcText },
    .{ "test_read_hard_cap_is_a_display_detail_not_a_replayed_payload", hardCapRpc },
};

fn readOne(ctx: *Case, request: anytype, flags: []const []const u8) !Json {
    const results = try tool.batch(ctx, &.{try cmd(ctx, "read", request)}, flags);
    try expectEq(@as(usize, 1), results.len);
    return results[0];
}

fn no(row: Json, key: []const u8) !void {
    try expect(row == .object and row.object.get(key) == null);
}

fn serialize(ctx: *Case, data: anytype) ![]const u8 {
    return std.json.Stringify.valueAlloc(ctx.a, data, .{});
}

fn noticeOutput(ctx: *Case, base: []const u8, suffix: []const u8) ![]const u8 {
    return std.mem.concat(ctx.a, u8, &.{ base, "\n\n", suffix });
}

fn notices(ctx: *Case) !void {
    const path = "lines.txt";
    const flags = &.{ "--tools", "read" };
    const small = "Hello, world!\nLine 2\nLine 3";
    try ctx.write(path, small);
    const initial = try readOne(ctx, .{ .path = path }, flags);
    try eql(small, try text(initial, "text"));
    try no(initial, "truncation");
    const beyond = try readOne(ctx, .{ .path = path, .offset = 100 }, flags);
    try expect(try truth(beyond, "isError"));
    try has(try text(beyond, "text"), "Offset 100 is beyond end of file (3 lines total)");

    var lines: [2500][]const u8 = undefined;
    for (&lines, 1..) |*line, i| line.* = try std.fmt.allocPrint(ctx.a, "Line {d}", .{i});
    try ctx.write(path, try std.mem.join(ctx.a, "\n", lines[0..100]));
    const half = try readOne(ctx, .{ .path = path, .offset = 51 }, flags);
    try eql(try std.mem.join(ctx.a, "\n", lines[50..100]), try text(half, "text"));
    const first_limit = try readOne(ctx, .{ .path = path, .limit = 10 }, flags);
    try eql(
        try noticeOutput(ctx, try std.mem.join(ctx.a, "\n", lines[0..10]), "[90 more lines in file. Use offset=11 to continue.]"),
        try text(first_limit, "text"),
    );
    try no(first_limit, "truncation");
    const mid = try readOne(ctx, .{ .path = path, .offset = 41, .limit = 20 }, flags);
    try eql(
        try noticeOutput(ctx, try std.mem.join(ctx.a, "\n", lines[40..60]), "[40 more lines in file. Use offset=61 to continue.]"),
        try text(mid, "text"),
    );
    const original = try std.mem.join(ctx.a, "\n", &lines);
    try ctx.write(path, original);
    const capped = try readOne(ctx, .{ .path = path }, flags);
    const current = try std.mem.join(ctx.a, "\n", lines[0..2000]);
    try eql(try noticeOutput(ctx, current, "[Showing lines 1-2000 of 2500. Use offset=2001 to continue.]"), try text(capped, "text"));
    try ctx.expectJson(try serialize(ctx, .{
        .truncated = true,
        .truncatedBy = "lines",
        .outputLines = 2000,
        .totalLines = 2500,
        .outputBytes = current.len,
        .totalBytes = original.len,
        .maxLines = 2000,
        .maxBytes = 51200,
        .lastLinePartial = false,
        .firstLineExceedsLimit = false,
    }), try field(capped, "truncation"));
    const page = try readOne(ctx, .{ .path = path, .offset = 3, .limit = 2100 }, flags);
    const page_info = try field(page, "truncation");
    try expect(try num(page_info, "totalLines") == 2100);
    const correct = try std.mem.join(ctx.a, "\n", lines[2..2102]);
    try expect(try num(page_info, "totalBytes") == @as(i64, @intCast(correct.len)));
    try has(try text(page, "text"), "Showing lines 3-2002 of 2500. Use offset=2003");
    try no(try readOne(ctx, .{ .path = path, .limit = 2000 }, flags), "truncation");

    var long: [500][]const u8 = undefined;
    for (&long, lines[0..500]) |*out, label| out.* = try std.mem.concat(ctx.a, u8, &.{ label, ": ", "x" ** 200 });
    const all = try std.mem.join(ctx.a, "\n", &long);
    try ctx.write(path, all);
    const clipped = try readOne(ctx, .{ .path = path }, flags);
    const cut = try field(clipped, "truncation");
    try eql("bytes", try text(cut, "truncatedBy"));
    try expect(try num(cut, "totalLines") == long.len);
    try expect(try num(cut, "totalBytes") == @as(i64, @intCast(all.len)));
    const n = std.math.cast(usize, try num(cut, "outputLines")) orelse return error.InvalidLineCount;
    try expect(n > 0 and n < long.len);
    const span = try std.mem.join(ctx.a, "\n", long[0..n]);
    try expect(try num(cut, "outputBytes") == @as(i64, @intCast(span.len)));
    try expect(span.len <= 51200);
    try expect((try std.mem.join(ctx.a, "\n", long[0 .. n + 1])).len > 51200);
    try eql(try noticeOutput(ctx, span, try std.fmt.allocPrint(ctx.a, "[Showing lines 1-{d} of 500 (50.0KB limit). Use offset={d} to continue.]", .{ n, n + 1 })), try text(clipped, "text"));
}

fn boundaries(ctx: *Case) !void {
    const path = "text";
    for ([_][]const u8{
        "",                                      "ok\n",                               "\n",         "abc\rdef\r", "x\n" ** 2000,
        ("x" ** 16383) ++ "\r\n" ++ ("z" ** 25), ("x" ** 16382) ++ "\u{1f7e1} text\n", "z" ** 51200,
    }) |data| {
        try ctx.write(path, data);
        const result = try readOne(ctx, .{ .path = path }, &.{});
        try eql(try std.mem.replaceOwned(u8, ctx.a, data, "\r\n", "\n"), try text(result, "text"));
        try no(result, "truncation");
    }
    try ctx.write(path, "\xef\xbb\xbf" ++ ("x" ** 51200) ++ "\r\nz");
    const first = try readOne(ctx, .{ .path = path }, &.{});
    const cap = try field(first, "truncation");
    try expect(try num(cap, "totalBytes") == 51202);
    try expect(try num(cap, "outputLines") == 1);
    try expect(std.mem.startsWith(u8, try text(first, "text"), ("x" ** 51200) ++ "\n\n"));
    try ctx.write(path, ("x" ** 51201) ++ "\r\nok\r\n");
    try has(try text(try readOne(ctx, .{ .path = path }, &.{}), "text"), "LineExceeds50KiB");
    try eql("ok\n", try text(try readOne(ctx, .{ .path = path, .offset = 2 }, &.{}), "text"));
    try eql("", try text(try readOne(ctx, .{ .path = path, .offset = 3 }, &.{}), "text"));
    try expect(try truth(try readOne(ctx, .{ .path = path, .offset = 4 }, &.{}), "isError"));
    try expect(try truth(try readOne(ctx, .{ .path = path, .limit = 0 }, &.{}), "isError"));
    try ctx.write(path, "\x00\nreadable\n\xff");
    try expect(try truth(try readOne(ctx, .{ .path = path }, &.{}), "isError"));
    try eql("readable\n\n[1 more lines in file. Use offset=3 to continue.]", try text(try readOne(ctx, .{ .path = path, .offset = 2, .limit = 1 }, &.{}), "text"));
}

fn windows(ctx: *Case) !void {
    // Keep the legacy batch sizes, range and seed. Use a different standalone
    // PRNG from Pi's code or CPython, with the same independent slice oracle.
    var gen = std.Random.DefaultPrng.init(316);
    const random = gen.random();
    const sizes = [_][]const u8{ "", "n", " \u{03bb} ", "\u{00df}", "\u{1f60a}", "\u{21e5}\t", "\u{6587}\u{4ef6}", "a" ** 64 };
    for (0..12) |_| {
        var calls: [12]Call = undefined;
        var expected: [12][]const u8 = undefined;
        for (&calls, &expected, 0..) |*call, *seen, index| {
            const total = random.intRangeAtMost(usize, 1, 47);
            var selected: [47][]const u8 = undefined;
            var buffer: std.ArrayList(u8) = .empty;
            if (random.boolean()) try buffer.appendSlice(ctx.a, "\xef\xbb\xbf");
            for (selected[0..total], 0..) |*line, i| {
                line.* = sizes[random.uintLessThan(usize, sizes.len)];
                try buffer.appendSlice(ctx.a, line.*);
                if (i + 1 < total) try buffer.appendSlice(ctx.a, if (random.boolean()) "\n" else "\r\n");
            }
            const rel = try std.fmt.allocPrint(ctx.a, "window-{d}", .{index});
            try ctx.write(rel, buffer.items);
            const offset = random.uintLessThan(usize, total);
            const count = random.intRangeAtMost(usize, 1, total + 1);
            call.* = try cmd(ctx, "read", .{ .path = rel, .offset = offset + 1, .limit = count });
            const value = try std.mem.join(ctx.a, "\n", selected[offset..@min(total, offset + count)]);
            seen.* = if (offset + count >= total) value else try noticeOutput(ctx, value, try std.fmt.allocPrint(ctx.a, "[{d} more lines in file. Use offset={d} to continue.]", .{ total - offset - count, offset + count + 1 }));
        }
        const rows = try tool.batch(ctx, &calls, &.{ "--tools", "read" });
        try expectEq(calls.len, rows.len);
        for (rows, expected) |row, wanted| {
            try expect(!try truth(row, "isError"));
            try no(row, "truncation");
            try eql(wanted, try text(row, "text"));
        }
    }
}

fn sparse(ctx: *Case) !void {
    const name = "unscanned-tail";
    const f = try ctx.dir.createFile(ctx.io, name, .{});
    defer f.close(ctx.io);
    try f.writeStreamingAll(ctx.io, "x\n" ** 2010);
    try f.setLength(ctx.io, 8 * 1024 * 1024 + 1);
    const row = try readOne(ctx, .{ .path = name }, &.{});
    try expect(!try truth(row, "isError"));
    const cap = try field(row, "truncation");
    try expect(try num(cap, "outputLines") == 2000);
    try expect(cap == .object);
    try expect((cap.object.get("totalLines") orelse .null) == .null);
    try expect((cap.object.get("totalBytes") orelse .null) == .null);
    try has(try text(row, "text"), "Continue with offset=2001");
}

fn rpcText(ctx: *Case) !void {
    const fixtures = [_][2][]const u8{
        .{ "test.txt", "Hello, world!\nLine 2\nLine 3" },
        .{ "not-an-image.png", "definitely not a png" },
        .{ "empty", "" },
    };
    var calls: [5]Call = undefined;
    for (fixtures, 0..) |data, i| {
        try ctx.write(data[0], data[1]);
        calls[i] = try cmd(ctx, "read", .{ .path = data[0] });
    }
    calls[3] = try cmd(ctx, "read", .{ .path = "missing" });
    calls[4] = try cmd(ctx, "read", .{ .path = "test.txt", .limit = 1 });
    const rows = try rpcResults(ctx, &calls, &.{ "--tools", "read", "--session", "read-text.jsonl" }, "read", "get_messages");
    const tools = try ctx.pick(rows, "type", "tool_execution_end");
    try expectEq(calls.len, tools.len);
    for (tools[0..3], fixtures) |event, data| {
        try expect(!try truth(event, "isError"));
        const result = try field(event, "result");
        try ctx.expectJson(try serialize(ctx, .{.{ .type = "text", .text = data[1] }}), try field(result, "content"));
        try eql(data[1], try text(result, "structuredContent"));
        try no(result, "details");
    }
    try expect(try truth(tools[3], "isError"));
    const missing = try field(tools[3], "result");
    try has(try text(try at(try field(missing, "content"), 0), "text"), "ENOENT");
    try no(missing, "structuredContent");
    try eql("Hello, world!\n\n[2 more lines in file. Use offset=2 to continue.]", try text(try field(tools[4], "result"), "structuredContent"));
    for (rows) |row| {
        if (row != .object) continue;
        const tag = row.object.get("type") orelse .null;
        if (tag == .string and Case.eql(tag.string, "tool_execution_end")) continue;
        try not(try serialize(ctx, row), "structuredContent");
    }
    try not(try ctx.read("read-text.jsonl"), "structuredContent");
}

fn hardCapRpc(ctx: *Case) !void {
    try ctx.write("many", ("hello\n" ** 2001) ++ "private-tail");
    const rows = try rpcResults(ctx, &.{try cmd(ctx, "read", .{ .path = "many" })}, &.{ "--tools", "read", "--session", "read-window.jsonl" }, "read", "get_messages");
    const tools = try ctx.pick(rows, "type", "tool_execution_end");
    try expectEq(@as(usize, 1), tools.len);
    const result = try field(tools[0], "result");
    const cap = try field(try field(result, "details"), "truncation");
    try eql(try text(try at(try field(result, "content"), 0), "text"), try text(result, "structuredContent"));
    try expect(try num(cap, "totalLines") == 2002);
    try expect(try num(cap, "outputLines") == 2000);
    try eql("lines", try text(cap, "truncatedBy"));
    try no(cap, "content");
    try not(try serialize(ctx, rows), "private-tail");
    try not(try serialize(ctx, rows[rows.len - 1]), "truncatedBy");
    try not(try ctx.read("read-window.jsonl"), "truncatedBy");
}
