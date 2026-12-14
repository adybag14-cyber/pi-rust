//! Inert projections from reviewed, SHA-256-pinned upstream fixture files.
const std = @import("std");
const c = @import("common.zig");
const Lit = @import("literals.zig");
const Value = c.Value;
const Context = c.Context;

const revision = "b008d46c1c1fd04c06ba26689613cc7a0b1c58ca";
const edit_path = "packages/coding-agent/test/tools.test.ts";
const edit_hash = "f575bdba695825babcc82823af2cc0ecfcee24ff75033137555a98af913ac4a8";
const prompt_path = "packages/coding-agent/test/prompt-templates.test.ts";
const prompt_hash = "b3600e2d17f3c27fc2e07ff1eaf2c8b00c95ae214cce2071cc90d1083cebf12a";
const model_path = "packages/coding-agent/test/model-resolver.test.ts";
const model_pins = .{
    .{ "packages/coding-agent/src/core/model-resolver.ts", "a5d540932a79218bf8d958ea635e3d978d7debbb97a81caa61aa5659092bc89a" },
    .{ model_path, "90a5725c670a370e9c77c151a18259398820155ccf17e4a2ecbdc0e4a3ee8e03" },
    .{ "packages/coding-agent/src/modes/interactive/model-search.ts", "11a8ecb91f99a9138f5a94d400149154fc978bc07d7f32a53461b137efbc71c8" },
    .{ "packages/coding-agent/test/model-search.test.ts", "1a2a86f52ceabd6353ddc97651ca926e2540e6fce3a66ce2b0935122560fefbc" },
    .{ "packages/coding-agent/src/cli/list-models.ts", "c3f20cb2bfeb25de8e9bc66e80a999cd6ddbafdadc8abffe9c7268bdc1d41b3d" },
    .{ "packages/coding-agent/src/cli/args.ts", "9675e9b4a3d6ebdeceb3707ad814c8007f55505f0d14d623a71614e2f983df70" },
    .{ "packages/tui/src/fuzzy.ts", "0bd2b29072e5824ce6e6f350dbffb7781ddbc636e6ef26041cf59bb32134ceb2" },
    .{ "packages/tui/test/fuzzy.test.ts", "45ba592277fd15504c446fde14f98c1b8c8b5fcda6aa9e1818780c5d61952ea4" },
};

fn pinned(ctx: Context, folder: []const u8, file: []const u8, digest: []const u8) ![]const u8 {
    const text = try ctx.readText(folder, file, 384 * 1024);
    try c.require256(text, digest, file);
    return text;
}

fn metadata(ctx: Context, path: []const u8, hash: []const u8) !Value {
    var result = c.object();
    const source = try std.fmt.allocPrint(ctx.a, "https://github.com/earendil-works/pi/blob/{s}/{s}", .{ revision, path });
    try c.set(&result, ctx.a, "reference", c.str(source));
    try c.set(&result, ctx.a, "license", c.str("LICENSES/pi.txt"));
    try c.set(&result, ctx.a, "sha256LF", c.str(hash));
    return result;
}

fn jsonOutput(ctx: Context, data: Value, target: []const u8, write: bool, comptime ascii: bool) !void {
    if (!write) {
        const saved = try ctx.json(try ctx.read(target, 2 * 1024 * 1024));
        if (!c.jsonEql(saved, data)) return error.StaleFixture;
        return;
    }
    const bytes = try std.json.Stringify.valueAlloc(ctx.a, data, .{ .whitespace = .indent_2, .escape_unicode = ascii });
    try ctx.finish(try std.mem.concat(ctx.a, u8, &.{ bytes, "\n" }), target, true);
}

fn lineNumber(text: []const u8, marker: usize) i64 {
    return @as(i64, @intCast(std.mem.count(u8, text[0..marker], "\n"))) + 1;
}

fn promptRow(ctx: Context, input: []const u8, line: i64, substitute: bool) !Value {
    var parser: Lit = .{ .ctx = ctx, .rest = input };
    const body = try parser.string(.template);
    var row = c.object();
    try c.set(&row, ctx.a, "line", .{ .integer = line });
    if (substitute) {
        try parser.must(",");
        const list = try parser.strings(.template);
        try parser.must(")).toBe(");
        const output = try parser.string(.template);
        _ = parser.take(",");
        try parser.must(");");
        try c.set(&row, ctx.a, "template", c.str(body));
        try c.set(&row, ctx.a, "args", list);
        try c.set(&row, ctx.a, "output", c.str(output));
    } else {
        try parser.must(")).toEqual(");
        const list = try parser.strings(.template);
        try parser.must(");");
        try c.set(&row, ctx.a, "input", c.str(body));
        try c.set(&row, ctx.a, "args", list);
    }
    return row;
}

fn promptRows(ctx: Context, source: []const u8, marker: []const u8, substitute: bool) !Value {
    var out = c.array(ctx.a);
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, source, pos, marker)) |found| {
        pos = found + marker.len;
        const row = promptRow(ctx, source[pos..], lineNumber(source, found), substitute) catch |err| switch (err) {
            // Named variables and computed arguments are not literal cases.
            error.ExpectedStringLiteral, error.ExpectedLiteralToken => continue,
            else => return err,
        };
        try out.array.append(row);
    }
    return out;
}

pub fn prompts(ctx: Context, folder: []const u8, write: bool) !void {
    const source = try pinned(ctx, folder, prompt_path, prompt_hash);
    const substitute = try promptRows(ctx, source, "expect(substituteArgs(", true);
    const parse = try promptRows(ctx, source, "expect(parseCommandArgs(", false);
    if (substitute.array.items.len != 80 or parse.array.items.len != 29) return error.WrongPromptCaseCount;
    var result = try metadata(ctx, prompt_path, prompt_hash);
    try c.set(&result, ctx.a, "substitute", substitute);
    try c.set(&result, ctx.a, "parse", parse);
    const target = "src/coding_agent/prompt_cases.json";
    if (!write) {
        try jsonOutput(ctx, result, target, false, false);
    } else {
        // Keep the existing one-row-per-assertion fixture format.
        var output = std.Io.Writer.Allocating.init(ctx.a);
        defer output.deinit();
        const w = &output.writer;
        try w.writeAll("{\n");
        for (result.object.keys(), result.object.values(), 0..) |key, value, i| {
            try w.print("  \"{s}\": ", .{key});
            if (value == .array) {
                try w.writeAll("[\n");
                for (value.array.items, 0..) |row, index| {
                    try w.writeAll("    ");
                    try jsonWithSpaces(ctx, w, row);
                    if (index + 1 < value.array.items.len) try w.writeByte(',');
                    try w.writeByte('\n');
                }
                try w.writeAll("  ]");
            } else try jsonWithSpaces(ctx, w, value);
            if (i + 1 < result.object.count()) try w.writeByte(',');
            try w.writeByte('\n');
        }
        try w.writeAll("}\n");
        try ctx.finish(output.written(), target, true);
    }
    std.debug.print("Compared {d} substitutions and {d} argument lists\n", .{ substitute.array.items.len, parse.array.items.len });
}

fn jsonWithSpaces(ctx: Context, w: *std.Io.Writer, val: Value) !void {
    switch (val) {
        .array => |list| {
            try w.writeByte('[');
            for (list.items, 0..) |item, i| {
                if (i != 0) try w.writeAll(", ");
                try jsonWithSpaces(ctx, w, item);
            }
            try w.writeByte(']');
        },
        .object => |obj| {
            try w.writeByte('{');
            for (obj.keys(), obj.values(), 0..) |key, value, i| {
                if (i != 0) try w.writeAll(", ");
                try jsonWithSpaces(ctx, w, c.str(key));
                try w.writeAll(": ");
                try jsonWithSpaces(ctx, w, value);
            }
            try w.writeByte('}');
        },
        else => try w.writeAll(try std.json.Stringify.valueAlloc(ctx.a, val, .{})),
    }
}

fn modelBody(ctx: Context, source: []const u8, begin: []const u8) ![]const u8 {
    var rows = c.lines(try c.between(source, begin, "\n];"));
    var body: std.ArrayList(u8) = .empty;
    while (rows.next()) |row| {
        if (c.hasPrefix(c.trim(row), "//")) continue;
        try body.appendSlice(ctx.a, row);
        try body.append(ctx.a, '\n');
    }
    return body.items;
}

pub fn modelReferences(ctx: Context, folder: []const u8, write: bool) !void {
    var raw: ?[]const u8 = null;
    inline for (model_pins) |pin| {
        const text = try pinned(ctx, folder, pin[0], pin[1]);
        if (comptime c.eql(pin[0], model_path)) raw = text;
    }
    const source = raw orelse return error.MissingModelReferencePin;
    var catalog = c.array(ctx.a);
    var lines = c.lines(try modelBody(ctx, source, "const referenceCatalog = ["));
    while (lines.next()) |line| {
        const row = c.trim(line);
        if (row.len == 0) continue;
        const start = "referenceModel(";
        const end = "),";
        if (!c.hasPrefix(row, start) or !c.hasSuffix(row, end)) return error.UnexpectedModelDeclaration;
        const data = try std.fmt.allocPrint(ctx.a, "[{s}]", .{row[start.len .. row.len - end.len]});
        var parser: Lit = .{ .ctx = ctx, .rest = data };
        const values = (try parser.value(0)).array.items;
        if (values.len < 2 or values.len > 3) return error.InvalidModelReference;
        _ = try c.string(values[0]);
        _ = try c.string(values[1]);
        if (values.len == 3 and values[2] != .integer) return error.InvalidModelReference;
        var descriptor = c.object();
        try c.set(&descriptor, ctx.a, "provider", values[0]);
        try c.set(&descriptor, ctx.a, "id", values[1]);
        try c.set(&descriptor, ctx.a, "name", values[1]);
        try c.set(&descriptor, ctx.a, "rank", if (values.len == 3) values[2] else .{ .integer = 0 });
        try catalog.array.append(descriptor);
    }
    const cases_text = try modelBody(ctx, source, "const referenceCases: ReferenceCase[] = [");
    var parser: Lit = .{ .ctx = ctx, .rest = try std.fmt.allocPrint(ctx.a, "[{s}]", .{cases_text}) };
    var cases = c.array(ctx.a);
    for ((try parser.value(0)).array.items) |item| {
        var request = c.object();
        try c.set(&request, ctx.a, "text", try c.field(item, "text"));
        inline for (.{
            .{ "thinkingSuffix", "thinking_suffix" },
            .{ "fuzzy", "fuzzy" },
            .{ "provider", "provider" },
            .{ "usable", "preferred_providers" },
        }) |rename| {
            if (item.object.get(rename[0])) |v| try c.set(&request, ctx.a, rename[1], v);
        }
        var expected = try c.field(item, "expected");
        if (expected == .string and c.eql(expected.string, "not-found")) {
            expected = c.object();
            try c.set(&expected, ctx.a, "not_found", .{ .bool = true });
        }
        var row = c.object();
        try c.set(&row, ctx.a, "request", request);
        try c.set(&row, ctx.a, "expected", expected);
        try cases.array.append(row);
    }
    if (catalog.array.items.len != 22 or cases.array.items.len != 38) return error.WrongModelCaseCount;
    var projected = c.object();
    try c.set(&projected, ctx.a, "catalog", catalog);
    try c.set(&projected, ctx.a, "cases", cases);
    try jsonOutput(ctx, projected, "src/coding_agent/model_reference_cases.json", write, false);
    std.debug.print("{d} LF source pins; 22 descriptors and 38 reference cases\n", .{model_pins.len});
}

fn firstLiteral(ctx: Context, text: []const u8, start: []const u8, close: []const u8) !?[]const u8 {
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, text, pos, start)) |found| {
        pos = found + start.len;
        var parser: Lit = .{ .ctx = ctx, .rest = text[pos..] };
        const result = parser.string(.strict_single) catch |err| switch (err) {
            error.ExpectedStringLiteral => continue,
            else => return err,
        };
        if (parser.take(close)) return result;
    }
    return null;
}

fn editLines(ctx: Context, text: []const u8, name: []const u8) ![]const u8 {
    const start = try std.fmt.allocPrint(ctx.a, "const {s} = [", .{name});
    const raw = try c.between(text, start, "].join(\"\\n\");");
    // The array can contain comments. Only parse literals from its body;
    // retain the reviewed Python selection of string tokens.
    var pos: usize = 0;
    var out: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    while (std.mem.indexOfAnyPos(u8, raw, pos, "\"'")) |quote| {
        var parser: Lit = .{ .ctx = ctx, .rest = raw[quote..] };
        const value = try parser.string(.strict_single);
        if (count != 0) try out.append(ctx.a, '\n');
        try out.appendSlice(ctx.a, value);
        pos = raw.len - parser.rest.len;
        count += 1;
    }
    if (count == 0) return error.MissingLiteralEditLines;
    return out.items;
}

const EditKind = enum { equal, contains, @"error", successOnly };
fn editRow(ctx: Context, text: []const u8, number: usize, counts: *[4]usize) !Value {
    var row = c.object();
    try c.set(&row, ctx.a, "line", .{ .integer = @intCast(number) });
    try c.set(&row, ctx.a, "fuzzy", .{ .bool = number < 2452 or number == 2619 });
    const source = (try firstLiteral(ctx, text, "writeFileSync(testFile, ", ");")) orelse
        try editLines(ctx, text, "originalContent");
    try c.set(&row, ctx.a, "source", c.str(source));

    var cases = c.array(ctx.a);
    var pos: usize = 0;
    const marker = "oldText: ";
    while (std.mem.indexOfPos(u8, text, pos, marker)) |at| {
        pos = at + marker.len;
        var parser: Lit = .{ .ctx = ctx, .rest = text[pos..] };
        const old = parser.string(.strict_single) catch |err| switch (err) {
            error.ExpectedStringLiteral => continue,
            else => return err,
        };
        if (!parser.take(", newText: ")) continue;
        const target = try parser.string(.strict_single);
        pos = text.len - parser.rest.len;
        var edit = c.object();
        try c.set(&edit, ctx.a, "oldText", c.str(old));
        try c.set(&edit, ctx.a, "newText", c.str(target));
        try cases.array.append(edit);
    }
    if (cases.array.items.len == 0 or cases.array.items.len > 2) return error.UnexpectedEditCount;
    try c.set(&row, ctx.a, "edits", cases);

    const assertion: struct { EditKind, Value } = blk: {
        if (std.mem.indexOf(u8, text, "expectedContent") != null)
            break :blk .{ .equal, c.str(try editLines(ctx, text, "expectedContent")) };
        if (std.mem.indexOf(u8, text, ".rejects.toThrow(/Found 2 occurrences/)") != null)
            break :blk .{ .@"error", c.str("OldTextNotUnique") };
        if (std.mem.indexOf(u8, text, ".rejects.toThrow(/Could not find the exact text/)") != null)
            break :blk .{ .@"error", c.str("OldTextNotFound") };
        if (try firstLiteral(ctx, text, ".toBe(", ")")) |val|
            break :blk .{ .equal, c.str(val) };
        if (try firstLiteral(ctx, text, "Buffer.from(", ")")) |val|
            break :blk .{ .equal, c.str(val) };
        if (try firstLiteral(ctx, text, "expect(content).toContain(", ")")) |val|
            break :blk .{ .contains, c.str(val) };
        if (number == 2464 and std.mem.indexOf(u8, text, "Successfully replaced") != null)
            break :blk .{ .successOnly, .{ .bool = true } };
        std.debug.print("edit assertion not recognized: line {d}\n", .{number});
        return error.UnknownEditAssertion;
    };
    counts[@intFromEnum(assertion[0])] += 1;
    try c.set(&row, ctx.a, @tagName(assertion[0]), assertion[1]);
    return row;
}

pub fn edits(ctx: Context, folder: []const u8, write: bool) !void {
    const source = try pinned(ctx, folder, edit_path, edit_hash);
    var counts: [4]usize = @splat(0);
    var rows = c.array(ctx.a);
    var lines = c.lines(source);
    var number: usize = 0;
    var start: ?struct { usize, usize } = null;
    while (lines.next()) |line| {
        number += 1;
        if (number < 2237) continue;
        const final = number == 2629;
        if (final or c.hasPrefix(c.trim(line), "it(\"")) {
            const offset = source.len - lines.rest().len - line.len - 1;
            if (start) |last| try rows.array.append(try editRow(ctx, source[last[0]..offset], last[1], &counts));
            start = .{ offset, number };
        }
        if (final) break;
    }
    if (number != 2629 or !std.mem.eql(usize, &counts, &.{ 18, 4, 3, 1 })) return error.WrongEditCoverage;
    var result = try metadata(ctx, edit_path, edit_hash);
    try c.set(&result, ctx.a, "cases", rows);
    try jsonOutput(ctx, result, "tests/edit-cases.json", write, true);
    std.debug.print("{d} selected Pi edit cases: 18 equal, 4 contains, 3 error, 1 receipt only\n", .{rows.array.items.len});
}
