//! Inert literal and array reader for hash-pinned TypeScript fixtures.
const std = @import("std");
const c = @import("common.zig");
const Value = c.Value;
const Reader = @This();

ctx: c.Context,
rest: []const u8,

pub fn ws(reader: *Reader) void {
    reader.rest = std.mem.trimStart(u8, reader.rest, c.whitespace);
}

pub fn take(reader: *Reader, token: []const u8) bool {
    reader.ws();
    if (!c.hasPrefix(reader.rest, token)) return false;
    reader.rest = reader.rest[token.len..];
    return true;
}

pub fn must(reader: *Reader, token: []const u8) !void {
    if (!reader.take(token)) return error.ExpectedLiteralToken;
}

pub const StringMode = enum { strict_single, escaped, template };

pub fn string(reader: *Reader, mode: StringMode) ![]const u8 {
    reader.ws();
    if (reader.rest.len < 2) return error.ExpectedStringLiteral;
    const opening = reader.rest[0];
    if (opening != '"' and opening != '\'' and (opening != 96 or mode != .template))
        return error.ExpectedStringLiteral;
    var decoded: std.ArrayList(u8) = .empty;
    var pos: usize = 1;
    while (pos < reader.rest.len) : (pos += 1) {
        const ch = reader.rest[pos];
        if (ch == opening) {
            const original = reader.rest[0 .. pos + 1];
            reader.rest = reader.rest[pos + 1 ..];
            if (opening == '"') return c.string(try reader.ctx.json(original));
            return decoded.toOwnedSlice(reader.ctx.a);
        }
        if (ch == '\n' or ch == '\r') return error.MultilineStringLiteral;
        if (opening == 96 and ch == '$' and pos + 1 < reader.rest.len and reader.rest[pos + 1] == '{')
            return error.InterpolationNotData;
        if (ch != '\\') {
            if (opening != '"') try decoded.append(reader.ctx.a, ch);
            continue;
        }
        if (mode == .strict_single and opening == '\'') return error.UnsupportedEscape;
        pos += 1;
        if (pos >= reader.rest.len) return error.UnclosedStringLiteral;
        if (opening == '"') continue; // JSON parser checks exact escape syntax.
        const byte = switch (reader.rest[pos]) {
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            '\'', '"', '\\', '$' => reader.rest[pos],
            else => return error.UnsupportedEscape,
        };
        try decoded.append(reader.ctx.a, byte);
    }
    return error.UnclosedStringLiteral;
}

pub fn strings(reader: *Reader, mode: StringMode) !Value {
    var out = c.array(reader.ctx.a);
    try reader.must("[");
    while (!reader.take("]")) {
        try out.array.append(c.str(try reader.string(mode)));
        if (!reader.take(",")) {
            try reader.must("]");
            break;
        }
    }
    return out;
}

/// Model test data only: arrays, plain objects, scalar strings, integers, and
/// booleans. Recursion is bounded; nothing can call into upstream source.
pub fn value(reader: *Reader, depth: usize) error{ OutOfMemory, InvalidLiteral }!Value {
    if (depth > 32) return error.InvalidLiteral;
    reader.ws();
    if (reader.rest.len == 0) return error.InvalidLiteral;
    if (reader.take("[")) {
        var result = c.array(reader.ctx.a);
        while (!reader.take("]")) {
            try result.array.append(try reader.value(depth + 1));
            if (!reader.take(",")) {
                if (!reader.take("]")) return error.InvalidLiteral;
                break;
            }
        }
        return result;
    }
    if (reader.take("{")) {
        var result = c.object();
        while (!reader.take("}")) {
            reader.ws();
            const key = if (reader.rest.len > 0 and (reader.rest[0] == '"' or reader.rest[0] == '\''))
                reader.string(.strict_single) catch |err| return narrow(err)
            else blk: {
                var end: usize = 0;
                while (end < reader.rest.len and std.ascii.isAlphabetic(reader.rest[end])) end += 1;
                if (end == 0) return error.InvalidLiteral;
                const label = reader.rest[0..end];
                reader.rest = reader.rest[end..];
                break :blk label;
            };
            if (!reader.take(":")) return error.InvalidLiteral;
            c.set(&result, reader.ctx.a, key, try reader.value(depth + 1)) catch |err| return narrow(err);
            if (!reader.take(",")) {
                if (!reader.take("}")) return error.InvalidLiteral;
                break;
            }
        }
        return result;
    }
    if (reader.rest[0] == '\'' or reader.rest[0] == '"')
        return c.str(reader.string(.strict_single) catch |err| return narrow(err));
    if (reader.take("true")) return .{ .bool = true };
    if (reader.take("false")) return .{ .bool = false };
    var end: usize = 0;
    while (end < reader.rest.len and std.ascii.isDigit(reader.rest[end])) end += 1;
    if (end == 0) return error.InvalidLiteral;
    const integer = std.fmt.parseInt(i64, reader.rest[0..end], 10) catch return error.InvalidLiteral;
    reader.rest = reader.rest[end..];
    return .{ .integer = integer };
}

fn narrow(err: anyerror) error{ OutOfMemory, InvalidLiteral } {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidLiteral;
}

test "inert TS readers preserve string forms and reject executable constructs" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const ctx: c.Context = .{ .a = pool.allocator(), .io = std.testing.io };
    var data: Reader = .{ .ctx = ctx, .rest = "[{text: 'á', rank: 0, ok: true},]" };
    const arr = try data.value(0);
    try std.testing.expectEqualStrings("á", try c.string(try c.field(arr.array.items[0], "text")));
    data.rest = "[foo(),]";
    try std.testing.expectError(error.InvalidLiteral, data.value(0));
    data.rest = "\x60hello ${person}\x60";
    try std.testing.expectError(error.InterpolationNotData, data.string(.template));
    data.rest = "\"\\u00a0\"";
    try std.testing.expectEqualStrings("\u{a0}", try data.string(.strict_single));
}
