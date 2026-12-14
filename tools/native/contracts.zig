//! Tiny readers for exact, reviewed CLI and RPC declaration formats, not a
//! TypeScript parser. Always check the separately reviewed source digest.
const std = @import("std");
const c = @import("common.zig");
const Value = c.Value;
const Allocator = c.Allocator;

const cli_path = "packages/coding-agent/src/cli/args.ts";
const rpc_path = "packages/coding-agent/src/modes/rpc/rpc-types.ts";
const cli_pin = "tests/cli-options.json";
const rpc_pin = "tests/rpc-commands.json";

fn word(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn option(name: []const u8) bool {
    if (name.len < 2 or name[0] != '-') return false;
    const first: usize = if (name[1] == '-') 2 else 1;
    if (name.len <= first or !std.ascii.isLower(name[first])) return false;
    for (name[first..]) |x| if (!std.ascii.isLower(x) and x != '-') return false;
    return true;
}

fn addName(names: *std.StringHashMapUnmanaged(void), a: Allocator, name: []const u8) !void {
    const entry = try names.getOrPut(a, name);
    if (entry.found_existing) return error.DuplicateDeclaration;
}

fn cliNames(a: Allocator, body: []const u8) !std.StringHashMapUnmanaged(void) {
    var names: std.StringHashMapUnmanaged(void) = .empty;
    var search: usize = 0;
    while (std.mem.indexOfPos(u8, body, search, "arg")) |at| {
        search = at + 3;
        if (at != 0 and word(body[at - 1])) continue;
        const start = std.mem.trimStart(u8, body[search..], c.whitespace);
        if (!c.hasPrefix(start, "===")) continue;
        const rhs = std.mem.trimStart(u8, start[3..], c.whitespace);
        if (!c.hasPrefix(rhs, "\"")) continue;
        const end = std.mem.indexOfScalarPos(u8, rhs, 1, '"') orelse return error.UnclosedLiteral;
        const name = rhs[1..end];
        if (option(name)) try addName(&names, a, name);
    }
    if (names.count() == 0) return error.NoDeclarationsFound;
    return names;
}

pub fn cli(ctx: c.Context, checkout: []const u8) !void {
    const pin = try ctx.json(try ctx.read(cli_pin, 16 * 1024));
    const source = try ctx.readText(checkout, cli_path, 128 * 1024);
    const source_pin = try c.string(try c.field(pin, "sha256LF"));
    try c.require256(source, source_pin, cli_path);
    var names = try cliNames(ctx.a, (try c.splitAt(source, "export function parseArgs")).after);
    const accepted = try c.field(pin, "accepted");
    const rejected = try c.field(pin, "rejected");
    if (accepted != .object or rejected != .array) return error.InvalidPin;
    for (accepted.object.keys()) |name| {
        if (!names.remove(name)) return error.CliSpellingMismatch;
    }
    for (rejected.array.items) |value| {
        if (!names.remove(try c.string(value))) return error.CliSpellingMismatch;
    }
    if (names.count() != 0) return error.CliSpellingMismatch;
    std.debug.print("{d} spellings: {d} accepted + {d} deliberately unsupported in fixture. args.ts (LF): {s}\n", .{
        accepted.object.count() + rejected.array.items.len, accepted.object.count(), rejected.array.items.len, source_pin,
    });
}

fn squash(a: Allocator, data: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var tokens = std.mem.tokenizeAny(u8, data, c.whitespace);
    while (tokens.next()) |token| {
        if (out.items.len > 0) try out.append(a, ' ');
        try out.appendSlice(a, token);
    }
    return out.toOwnedSlice(a);
}

fn fields(a: Allocator, data: []const u8) !Value {
    const block = c.trim(data);
    if (block.len < 2 or block[0] != '{' or block[block.len - 1] != '}') return error.ExpectedObjectDeclaration;
    const body = block[1 .. block.len - 1];
    var out = c.object();
    var start: usize = 0;
    var depth: usize = 0;
    for (body, 0..) |char, i| {
        switch (char) {
            '{', '<' => depth += 1,
            '}', '>' => {
                if (depth == 0) return error.UnbalancedField;
                depth -= 1;
            },
            ';' => if (depth == 0) {
                try addField(a, &out, body[start..i]);
                start = i + 1;
            },
            else => {},
        }
    }
    if (depth != 0) return error.UnbalancedField;
    try addField(a, &out, body[start..]);
    return out;
}

fn addField(a: Allocator, dst: *Value, raw: []const u8) !void {
    const decl = try squash(a, raw);
    if (decl.len == 0) return;
    const split = try c.splitAt(decl, ": ");
    const name = if (c.hasSuffix(split.before, "?")) split.before[0 .. split.before.len - 1] else split.before;
    if (name.len == 0 or split.after.len == 0) return error.InvalidField;
    for (name) |ch| if (!word(ch)) return error.InvalidField;
    try c.set(dst, a, split.before, c.str(split.after));
}

fn variantMarker(text: []const u8, start: usize) ?struct { stop: usize, object_at: usize } {
    var search = start;
    while (std.mem.indexOfScalarPos(u8, text, search, '|')) |i| {
        search = i + 1;
        const rest = std.mem.trimStart(u8, text[search..], c.whitespace);
        if (!c.hasPrefix(rest, "{")) continue;
        if (c.hasPrefix(std.mem.trimStart(u8, rest[1..], c.whitespace), "id?:"))
            return .{ .stop = i, .object_at = text.len - rest.len };
    }
    return null;
}

fn arms(ctx: c.Context, section: []const u8, key: []const u8) !Value {
    var cleaned: std.ArrayList(u8) = .empty;
    var lines = c.lines(section);
    while (lines.next()) |line| {
        const end = std.mem.indexOf(u8, line, "//") orelse line.len;
        try cleaned.appendSlice(ctx.a, line[0..end]);
        try cleaned.append(ctx.a, '\n');
    }
    const body = cleaned.items;
    var variant = variantMarker(body, 0) orelse return error.ExpectedUnionVariants;
    if (c.trim(body[0..variant.stop]).len != 0) return error.UnexpectedUnionPrefix;
    var variants = c.object();
    while (true) {
        const next = variantMarker(body, variant.object_at);
        const block = c.trim(body[variant.object_at..if (next) |found| found.stop else body.len]);
        var props = try fields(ctx.a, if (c.hasSuffix(block, ";")) block[0 .. block.len - 1] else block);
        const label = try c.string(try ctx.json(try c.string(try c.field(props, key))));
        if (label.len == 0) return error.InvalidDeclarationName;
        for (label) |ch| if (!std.ascii.isLower(ch) and ch != '_') return error.InvalidDeclarationName;
        if (!c.eql(try c.string(try c.field(props, "id?")), "string")) return error.InvalidIdType;
        _ = props.object.orderedRemove(key);
        _ = props.object.orderedRemove("id?");
        try c.set(&variants, ctx.a, label, props);
        variant = next orelse break;
    }
    return variants;
}

fn rpcProjection(ctx: c.Context, data: []const u8) !Value {
    const reqs = try arms(ctx, try c.between(data, "export type RpcCommand =", "// RPC Slash Command"), "type");
    const resp = try arms(ctx, try c.between(data, "export type RpcResponse =", "// Error response"), "command");
    const state = try fields(ctx.a, try std.fmt.allocPrint(ctx.a, "{s}}}", .{
        try c.between(data, "export interface RpcSessionState ", "\n}"),
    }));
    if (reqs.object.count() != resp.object.count()) return error.UnmatchedResponse;
    var out = c.object();
    for (reqs.object.keys(), reqs.object.values()) |key, request| {
        const envelope = try c.field(resp, key);
        const payload = envelope.object.get("data");
        if (envelope.object.count() != @as(usize, if (payload == null) 2 else 3) or
            !c.eql(try c.string(try c.field(envelope, "type")), "\"response\"") or
            !c.eql(try c.string(try c.field(envelope, "success")), "true"))
            return error.UnexpectedResponseEnvelope;
        var shape = c.object();
        try c.set(&shape, ctx.a, "request", request);
        if (payload) |item| {
            var body = try c.string(item);
            if (c.hasSuffix(body, " | null")) {
                try c.set(&shape, ctx.a, "nullable", .{ .bool = true });
                body = body[0 .. body.len - " | null".len];
            }
            const projection = if (c.eql(body, "RpcSessionState")) state else if (c.hasPrefix(body, "{")) try fields(ctx.a, body) else if (c.eql(body, "Model<any>") or c.eql(body, "CompactionResult") or
                c.eql(body, "BashResult") or c.eql(body, "SessionStats")) c.str(body) else return error.UnknownResponsePayload;
            try c.set(&shape, ctx.a, "data", projection);
        }
        try c.set(&out, ctx.a, key, shape);
    }
    return out;
}

pub fn rpc(ctx: c.Context, checkout: []const u8, write: bool) !void {
    var pin = try ctx.json(try ctx.read(rpc_pin, 256 * 1024));
    const source = try ctx.readText(checkout, rpc_path, 128 * 1024);
    const source_pin = try c.string(try c.field(pin, "sha256LF"));
    try c.require256(source, source_pin, rpc_path);
    const wire = try rpcProjection(ctx, source);
    const order = try c.field(pin, "commands");
    if (order != .array or wire.object.count() != order.array.items.len) return error.RpcOrderMismatch;
    for (wire.object.keys(), order.array.items) |key, saved| {
        if (!c.eql(key, try c.string(saved))) return error.RpcOrderMismatch;
    }
    if (write) {
        try pin.object.put(ctx.a, "wire", wire);
        const rendered = try std.json.Stringify.valueAlloc(ctx.a, pin, .{ .whitespace = .indent_2 });
        try ctx.finish(try std.mem.concat(ctx.a, u8, &.{ rendered, "\n" }), rpc_pin, true);
    } else if (!c.jsonEql(wire, try c.field(pin, "wire"))) return error.RpcProjectionMismatch;
    std.debug.print("{d} request and success declarations match. rpc-types.ts (LF): {s}\n", .{
        wire.object.count(), source_pin,
    });
}

test "CLI declaration scan rejects duplicates, ignores other comparisons" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const names = try cliNames(a, "complex_arg === \"--x\"; arg !== \"--z\"; arg === \"--y\"; arg === \"-h\";");
    try std.testing.expectEqual(@as(usize, 2), names.count());
    try std.testing.expect(names.contains("--y") and names.contains("-h"));
    try std.testing.expectError(error.DuplicateDeclaration, cliNames(a, "arg === \"-h\" || arg === \"-h\""));
}

test "RPC field scan preserves nested separators and rejects malformed or duplicate fields" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const shape = try fields(a, "{ id?: string;   data: { x: N<A>; y: string   | null }; final: boolean }");
    try std.testing.expectEqualStrings("{ x: N<A>; y: string | null }", try c.string(try c.field(shape, "data")));
    try std.testing.expectError(error.UnbalancedField, fields(a, "{ a: N<x; }"));
    try std.testing.expectError(error.DuplicateKey, fields(a, "{ a: string; a: string }"));
}
