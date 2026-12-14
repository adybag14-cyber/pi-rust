//! Offline Unicode 17.0.0 projections reproduced from hash-pinned UCD files.
const std = @import("std");
const c = @import("common.zig");
const Context = c.Context;
const Writer = std.Io.Writer;
const n_scalars = 0x110000;

const unicode_data = "UnicodeData.txt";
const core_data = "DerivedCoreProperties.txt";
const norm_props = "DerivedNormalizationProps.txt";
const norm_test = "NormalizationTest.txt";
const grapheme_props = "GraphemeBreakProperty.txt";
const grapheme_test = "GraphemeBreakTest.txt";
const word_props = "WordBreakProperty.txt";
const word_test = "WordBreakTest.txt";
const emoji = "emoji-data.txt";
const license = "license.txt";

const pins = std.StaticStringMap([]const u8).initComptime(.{
    .{ unicode_data, "2e1efc1dcb59c575eedf5ccae60f95229f706ee6d031835247d843c11d96470c" },
    .{ core_data, "24c7fed1195c482faaefd5c1e7eb821c5ee1fb6de07ecdbaa64b56a99da22c08" },
    .{ norm_props, "71fd6a206a2c0cdd41feb6b7f656aa31091db45e9cedc926985d718397f9e488" },
    .{ norm_test, "5019ffd530751a741900c849c0e010332f142a3612234639bd200b82138a87db" },
    .{ grapheme_props, "d6b51d1d2ae5c33b451b7ed994b48f1f4dc62b2272a5831e7fd418514a6bae89" },
    .{ grapheme_test, "e2d134d2c52919bace503ebb6a551c1855fe1a1faec18478c78fff254a1793ec" },
    .{ emoji, "2cb2bb9455cda83e8481541ecf5b6dfda66a3bb89efa3fa7c5297eccf607b72b" },
    .{ license, "e7a93b009565cfce55919a381437ac4db883e9da2126fa28b91d12732bc53d96" },
    .{ word_props, "72274cac1e6b919507db35655c3e175aa27274668a1ece95c28d2069f2ad9852" },
    .{ word_test, "1de23a75f37904abc7d206239ee8d34f8fdf0fb4ab32a7174dfbabbde25419b2" },
});

fn verified(ctx: Context, folder: []const u8, name: []const u8) ![]const u8 {
    const data = try ctx.readUnder(folder, name, 8 * 1024 * 1024);
    try c.require256(data, pins.get(name) orelse return error.UnknownUnicodeFile, name);
    if (!std.unicode.utf8ValidateSlice(data)) return error.InvalidUtf8;
    return data;
}

fn scalar(raw: []const u8) !u32 {
    const result = try std.fmt.parseInt(u32, c.trim(raw), 16);
    if (result >= n_scalars) return error.CodePointOutOfRange;
    return result;
}

fn span(raw: []const u8) !struct { usize, usize } {
    const at = std.mem.indexOf(u8, raw, "..") orelse {
        const cp = try scalar(raw);
        return .{ cp, cp + 1 };
    };
    const left = try scalar(raw[0..at]);
    const right = try scalar(raw[at + 2 ..]);
    if (left > right) return error.DescendingSpan;
    return .{ left, right + 1 };
}

fn withoutComment(line: []const u8) []const u8 {
    return c.trim(line[0 .. std.mem.indexOfScalar(u8, line, '#') orelse line.len]);
}

fn cell(it: *std.mem.SplitIterator(u8, .scalar)) ![]const u8 {
    return c.trim(it.next() orelse return error.MissingUnicodeField);
}

fn fill(flags: []u8, range: struct { usize, usize }, value: u8) void {
    for (flags[range[0]..range[1]]) |*bit| bit.* |= value;
}

fn emitterList(w: *Writer, comptime width: usize, comptime format: []const u8, data: []const u32) !void {
    for (data, 0..) |value, i| {
        if (i % width == 0) try w.writeAll("    ") else try w.writeByte(' ');
        try w.print(format ++ ",", .{value});
        if (i % width == width - 1 or i + 1 == data.len) try w.writeByte('\n');
    }
}

fn emitterArray(w: *Writer, label: []const u8, data: []const u32) !void {
    try w.print("pub const {s} = [_]u32{{\n", .{label});
    try emitterList(w, 8, "0x{X}", data);
    try w.writeAll("};\n");
}

fn emitterRows(w: *Writer, name: []const u8, comptime fields: usize, comptime width: usize, data: []const [fields]u32) !void {
    try w.print("pub const {s} = [_][{d}]u21{{\n", .{ name, fields });
    for (data, 0..) |row, i| {
        try w.writeAll(if (i % width == 0) "    .{ " else " .{ ");
        for (row, 0..) |cp, j| {
            if (j != 0) try w.writeAll(", ");
            try w.print("0x{X}", .{cp});
        }
        try w.writeAll(" },");
        if (i % width == width - 1 or i + 1 == data.len) try w.writeByte('\n');
    }
    try w.writeAll("};\n");
}

fn transitions(ctx: Context, flags: []const u8, comptime shift: u5) ![]const u32 {
    var out: std.ArrayList(u32) = .empty;
    for (flags, 0..) |flag, i| if (i == 0 or flag != flags[i - 1]) {
        try out.append(ctx.a, (@as(u32, @intCast(i)) << shift) | flag);
    };
    return out.items;
}

pub fn modelWords(ctx: Context, folder: []const u8, write: bool) !void {
    const flags = try ctx.a.alloc(u8, n_scalars);
    @memset(flags, 0);
    var upper: std.ArrayList(u32) = .empty;
    var lower: std.ArrayList(u32) = .empty;
    var start: ?u32 = null;
    var rows = c.lines(try verified(ctx, folder, unicode_data));
    var previous: ?u32 = null;
    while (rows.next()) |line| {
        if (line.len == 0) continue;
        var fields = std.mem.splitScalar(u8, line, ';');
        const cp = try scalar(try cell(&fields));
        if (previous) |last| if (cp <= last) return error.UnorderedUnicodeData;
        previous = cp;
        const label = try cell(&fields);
        const category = try cell(&fields);
        if (category.len != 2) return error.InvalidUnicodeCategory;
        if (c.hasSuffix(label, ", First>")) {
            if (start != null) return error.NestedUnicodeRange;
            start = cp;
            continue;
        }
        if ((start != null) != c.hasSuffix(label, ", Last>")) return error.UnpairedUnicodeRange;
        if (category[0] == 'L' or category[0] == 'N') fill(flags, .{ start orelse cp, cp + 1 }, 1);
        start = null;
        for (0..10) |_| _ = try cell(&fields);
        const mapping = try cell(&fields);
        if (mapping.len != 0) {
            try upper.append(ctx.a, cp);
            try lower.append(ctx.a, try scalar(mapping));
        }
    }
    if (start != null) return error.UnpairedUnicodeRange;
    rows = c.lines(try verified(ctx, folder, core_data));
    while (rows.next()) |line| {
        const record = withoutComment(line);
        if (record.len == 0) continue;
        var fields = std.mem.splitScalar(u8, record, ';');
        const range = try cell(&fields);
        const category = try cell(&fields);
        const bit: u8 = if (c.eql(category, "Cased")) 2 else if (c.eql(category, "Case_Ignorable")) 4 else continue;
        fill(flags, try span(range), bit);
    }
    const runs = try transitions(ctx, flags, 3);
    var out = Writer.Allocating.init(ctx.a);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll("// Unicode 17.0.0. Generated by tools/native/ucd.zig.\n" ++
        "// See LICENSES/Unicode-3.0.txt. Used for catalog search only.\n" ++
        "// Properties are (first scalar << 3) | Cased/Case_Ignorable/word bits.\n" ++
        "// zig fmt: off\n");
    try emitterArray(w, "properties", runs);
    try emitterArray(w, "uppercase", upper.items);
    try emitterArray(w, "lowercase", lower.items);
    try w.writeAll("// zig fmt: on\n");
    try ctx.finish(out.written(), "src/tui/model_word_data.zig", write);
    std.debug.print("{d} property transitions; {d} simple lowercase mappings\n", .{ runs.len, lower.items.len });
}

const GCB = enum(u8) { Other, CR, LF, Control, Extend, ZWJ, Regional_Indicator, Prepend, SpacingMark, L, V, T, LV, LVT };
const InCB = enum(u8) { None, Consonant, Linker, Extend };

pub fn graphemes(ctx: Context, folder: []const u8, write: bool) !void {
    const flags = try ctx.a.alloc(u8, n_scalars);
    @memset(flags, 0);
    for ([_][]const u8{ grapheme_props, core_data, emoji }, 0..) |name, i| {
        var rows = c.lines(try verified(ctx, folder, name));
        while (rows.next()) |row| {
            const record = withoutComment(row);
            if (record.len == 0) continue;
            var fields = std.mem.splitScalar(u8, record, ';');
            const range = try cell(&fields);
            const category = try cell(&fields);
            const bit: u8 = if (i == 0) blk: {
                const rule = std.meta.stringToEnum(GCB, category) orelse return error.UnknownGraphemeClass;
                if (rule == .LV or rule == .LVT) continue;
                break :blk @intFromEnum(rule);
            } else if (c.eql(category, "InCB")) @intFromEnum(
                std.meta.stringToEnum(InCB, try cell(&fields)) orelse return error.UnknownConjunctClass,
            ) << 4 else if (c.eql(category, "Extended_Pictographic")) 64 else continue;
            fill(flags, try span(range), bit);
        }
    }
    var table = Writer.Allocating.init(ctx.a);
    defer table.deinit();
    try table.writer.writeAll("//! Generated by tools/native/ucd.zig from Unicode 17.0.0.\n" ++
        "//! Copyright Unicode, Inc. See LICENSES/Unicode-3.0.txt.\n" ++
        "// zig fmt: off\npub const transitions = [_]u32{\n");
    try emitterList(&table.writer, 8, "0x{x:0>8}", try transitions(ctx, flags, 8));
    try table.writer.writeAll("};\n");

    var cases = Writer.Allocating.init(ctx.a);
    defer cases.deinit();
    var rows = c.lines(try verified(ctx, folder, grapheme_test));
    var count: usize = 0;
    while (rows.next()) |row| {
        const record = withoutComment(row);
        if (record.len == 0) continue;
        const left = "÷ ";
        const right = " ÷";
        if (record.len < left.len + right.len or !c.hasPrefix(record, left) or !c.hasSuffix(record, right))
            return error.InvalidGraphemeFixture;
        var tokens = std.mem.tokenizeScalar(u8, record[left.len .. record.len - right.len], ' ');
        var want_scalar = true;
        while (tokens.next()) |token| {
            if (want_scalar) {
                _ = try scalar(token);
                try cases.writer.writeAll(token);
            } else if (c.eql(token, "×")) {
                try cases.writer.writeByte('-');
            } else if (c.eql(token, "÷")) {
                try cases.writer.writeByte(' ');
            } else return error.InvalidGraphemeFixture;
            want_scalar = !want_scalar;
        }
        if (want_scalar) return error.InvalidGraphemeFixture;
        try cases.writer.writeByte('\n');
        count += 1;
    }
    if (count != 766) return error.WrongGraphemeCaseCount;
    const license_text = try verified(ctx, folder, license);
    try ctx.finish(table.written(), "src/tui/grapheme_data.zig", write);
    try ctx.finish(cases.written(), "src/tui/grapheme_cases.txt", write);
    try ctx.finish(license_text, "LICENSES/Unicode-3.0.txt", write);
    std.debug.print("Grapheme tables, {d} cases, and Unicode license verified against pinned inputs.\n", .{count});
}

const WB = enum(u5) { Other, CR, LF, Newline, Extend, ZWJ, Regional_Indicator, Format, Katakana, Hebrew_Letter, ALetter, Single_Quote, Double_Quote, MidNumLet, MidLetter, MidNum, Numeric, ExtendNumLet, WSegSpace };

/// The grapheme projection already provides Extended_Pictographic.
pub fn wordBoundaries(ctx: Context, folder: []const u8, write: bool) !void {
    const flags = try ctx.a.alloc(u8, n_scalars);
    @memset(flags, 0);
    var definitions = c.lines(try verified(ctx, folder, word_props));
    while (definitions.next()) |row| {
        const record = withoutComment(row);
        if (record.len == 0) continue;
        var fields = std.mem.splitScalar(u8, record, ';');
        const range = try span(try cell(&fields));
        const kind = std.meta.stringToEnum(WB, try cell(&fields)) orelse return error.UnknownWordClass;
        for (flags[range[0]..range[1]]) |*value| {
            if (value.* != 0) return error.OverlappingWordClass;
            value.* = @intFromEnum(kind);
        }
    }
    var table = Writer.Allocating.init(ctx.a);
    defer table.deinit();
    try table.writer.writeAll("//! Generated by tools/native/ucd.zig from Unicode 17.0.0.\n" ++
        "//! Copyright Unicode, Inc. See LICENSES/Unicode-3.0.txt.\n" ++
        "// zig fmt: off\npub const transitions = [_]u32{\n");
    try emitterList(&table.writer, 8, "0x{x:0>8}", try transitions(ctx, flags, 5));
    try table.writer.writeAll("};\n");

    var cases = Writer.Allocating.init(ctx.a);
    defer cases.deinit();
    var rows = c.lines(try verified(ctx, folder, word_test));
    var count: usize = 0;
    while (rows.next()) |row| {
        const record = withoutComment(row);
        if (record.len == 0) continue;
        const left = "÷ ";
        const right = " ÷";
        if (record.len < left.len + right.len or !c.hasPrefix(record, left) or !c.hasSuffix(record, right))
            return error.InvalidWordFixture;
        var tokens = std.mem.tokenizeScalar(u8, record[left.len .. record.len - right.len], ' ');
        var want_scalar = true;
        while (tokens.next()) |token| {
            if (want_scalar) {
                _ = try scalar(token);
                try cases.writer.writeAll(token);
            } else if (c.eql(token, "×")) {
                try cases.writer.writeByte('-');
            } else if (c.eql(token, "÷")) {
                try cases.writer.writeByte(' ');
            } else return error.InvalidWordFixture;
            want_scalar = !want_scalar;
        }
        if (want_scalar) return error.InvalidWordFixture;
        try cases.writer.writeByte('\n');
        count += 1;
    }
    if (count != 1944) return error.WrongWordCaseCount;
    try ctx.finish(table.written(), "src/tui/word_boundary_data.zig", write);
    try ctx.finish(cases.written(), "src/tui/word_boundary_cases.txt", write);
    std.debug.print("Word boundary table and {d} Unicode fixtures reproduced from pinned inputs.\n", .{count});
}

fn order(_: void, left: [3]u32, right: [3]u32) bool {
    for (left, right) |x, y| if (x != y) return x < y;
    return false;
}

pub fn normalization(ctx: Context, folder: []const u8, write: bool, verify_cases: bool) !void {
    const excluded = try ctx.a.alloc(u8, n_scalars);
    @memset(excluded, 0);
    var rows = c.lines(try verified(ctx, folder, norm_props));
    while (rows.next()) |row| {
        const record = withoutComment(row);
        if (record.len == 0) continue;
        var fields = std.mem.splitScalar(u8, record, ';');
        const range = try cell(&fields);
        if (c.eql(try cell(&fields), "Full_Composition_Exclusion")) fill(excluded, try span(range), 1);
    }

    var canonical: std.ArrayList([3]u32) = .empty;
    var classes: std.ArrayList([2]u32) = .empty;
    var compatibility: std.ArrayList([3]u32) = .empty;
    var sequence: std.ArrayList(u32) = .empty;
    var compositions: std.ArrayList([3]u32) = .empty;
    var previous: ?u32 = null;
    rows = c.lines(try verified(ctx, folder, unicode_data));
    while (rows.next()) |row| {
        if (row.len == 0) continue;
        var fields = std.mem.splitScalar(u8, row, ';');
        const cp = try scalar(try cell(&fields));
        if (previous) |prev| if (cp <= prev) return error.UnorderedUnicodeData;
        previous = cp;
        _ = try cell(&fields);
        _ = try cell(&fields);
        const class = try std.fmt.parseInt(u8, try cell(&fields), 10);
        _ = try cell(&fields);
        const decomposition = try cell(&fields);
        if (class != 0) try classes.append(ctx.a, .{ cp, class });
        if (decomposition.len == 0) continue;
        var tokens = std.mem.tokenizeAny(u8, decomposition, c.whitespace);
        const compat = decomposition[0] == '<';
        if (compat) {
            const kind = tokens.next() orelse return error.InvalidDecomposition;
            if (!c.hasSuffix(kind, ">")) return error.InvalidDecomposition;
            const start: u32 = @intCast(sequence.items.len);
            while (tokens.next()) |token| {
                const child = try scalar(token);
                if (child == 0) return error.InvalidDecomposition;
                try sequence.append(ctx.a, child);
            }
            if (sequence.items.len == start) return error.InvalidDecomposition;
            try compatibility.append(ctx.a, .{ cp, start, @intCast(sequence.items.len - start) });
        } else {
            const first = try scalar(tokens.next() orelse return error.InvalidDecomposition);
            const second = if (tokens.next()) |next| try scalar(next) else null;
            if (first == 0 or second == 0 or tokens.next() != null) return error.InvalidDecomposition;
            try canonical.append(ctx.a, .{ cp, first, second orelse 0 });
            if (second) |right| if (excluded[cp] == 0)
                try compositions.append(ctx.a, .{ first, right, cp });
        }
    }
    std.mem.sort([3]u32, compositions.items, {}, order);
    for (compositions.items, 0..) |pair, i| {
        if (i > 0 and pair[0] == compositions.items[i - 1][0] and pair[1] == compositions.items[i - 1][1])
            return error.AmbiguousComposition;
    }
    if (verify_cases) {
        rows = c.lines(try verified(ctx, folder, norm_test));
        var count: usize = 0;
        while (rows.next()) |row| {
            if (row.len > 0 and row[0] != '#' and row[0] != '@') count += 1;
        }
        std.debug.print("{d} reference normalization cases\n", .{count});
    }

    var out = Writer.Allocating.init(ctx.a);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll("// Generated by tools/native/ucd.zig. Unicode 17.0.0.\n" ++
        "// Copyright 1991-2026 Unicode, Inc. See LICENSES/Unicode-3.0.txt.\n" ++
        "// U+codepoint, first decomposition, optional second (0 when absent).\n" ++
        "// zig fmt: off\n");
    try emitterRows(w, "canonical", 3, 4, canonical.items);
    try w.writeAll("\n// U+codepoint and nonzero canonical combining class.\n");
    try emitterRows(w, "classes", 2, 6, classes.items);
    try w.writeAll("\n// Compatibility only: codepoint, sequence offset, length.\n");
    try emitterRows(w, "compatibility", 3, 4, compatibility.items);
    try w.writeAll("\npub const sequence = [_]u21{\n");
    try emitterList(w, 12, "0x{X}", sequence.items);
    try w.writeAll("};\n\n// Sorted composition pairs, excluding Full_Composition_Exclusion.\n");
    try emitterRows(w, "compositions", 3, 4, compositions.items);
    try w.writeAll("// zig fmt: on\n");
    try ctx.finish(out.written(), "src/agent/normalization_data.zig", write);
    std.debug.print("{d} canonical mappings; {d} nonzero combining classes; {d} compatibility mappings; {d} composition pairs\n", .{
        canonical.items.len, classes.items.len, compatibility.items.len, compositions.items.len,
    });
}

test "checked UCD spans include their last position without uint overflow" {
    try std.testing.expectEqual(@as(usize, 0x110000), (try span("10FFFF"))[1]);
    try std.testing.expectEqual(@as(usize, 0x44), (try span("0041..0043"))[1]);
    try std.testing.expectError(error.DescendingSpan, span("0044..0043"));
    try std.testing.expectError(error.CodePointOutOfRange, span("10FFFE..110000"));
}
