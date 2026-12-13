//! Canonical line input and bounded multiline paste. A paste is a single
//! literal message: no line in it can execute a local slash command.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const render = @import("render.zig");

pub const enable_paste = "\x1b[?2004h";
pub const disable_paste = "\x1b[?2004l";
const start = "\x1b[200~";
const end = "\x1b[201~";
const limit = 8 * 1024 * 1024;

pub const Message = struct {
    text: []u8,
    literal: bool,
};

pub fn line(reader: *Io.Reader, a: Allocator) ![]u8 {
    var budget: usize = limit;
    return readLine(reader, a, &budget);
}

fn readLine(reader: *Io.Reader, a: Allocator, budget: *usize) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(a);
    while (true) {
        const b = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => if (buf.items.len == 0) return error.EndOfStream else break,
            else => return err,
        };
        if (b == '\n') break;
        if (budget.* == 0) return error.LineTooLong;
        budget.* -= 1;
        if (b != '\r') try buf.append(a, b);
    }
    return buf.toOwnedSlice(a);
}

pub fn read(reader: *Io.Reader, a: Allocator, io: ?Io) !Message {
    return readBounded(reader, a, io, limit);
}

fn readBounded(reader: *Io.Reader, a: Allocator, io: ?Io, max: usize) !Message {
    var remaining = max;
    var block = false;
    var pasted = false;
    var open = false;
    var first = true;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    while (true) {
        const raw = readLine(reader, a, &remaining) catch |err| switch (err) {
            error.EndOfStream => if (block or open) return error.UnterminatedPaste else return err,
            else => return err,
        };
        defer a.free(raw);
        if (!block and !open and std.mem.eql(u8, std.mem.trim(u8, raw, " \t"), "/paste")) {
            block = true;
            if (io) |channel| try render.printLine(channel, "Paste mode: enter /send on a line by itself or /cancel to discard.");
            continue;
        }
        if (block and !open) {
            if (std.mem.eql(u8, raw, "/send")) break;
            if (std.mem.eql(u8, raw, "/cancel")) {
                out.clearRetainingCapacity();
                break;
            }
        }
        if (!first) {
            if (remaining == 0) return error.LineTooLong;
            remaining -= 1;
            try out.append(a, '\n');
        }
        first = false;
        var rest: []const u8 = raw;
        while (std.mem.indexOfScalar(u8, rest, 0x1b)) |i| {
            try out.appendSlice(a, rest[0..i]);
            rest = rest[i..];
            if (std.mem.startsWith(u8, rest, start)) {
                if (open) return error.InvalidPaste;
                open = true;
                pasted = true;
                rest = rest[start.len..];
            } else if (std.mem.startsWith(u8, rest, end)) {
                if (!open) return error.InvalidPaste;
                open = false;
                rest = rest[end.len..];
            } else if (open or block) {
                return error.InvalidPaste;
            } else {
                // Ordinary terminal input: strip no controls here. In
                // particular, never turn an arrow key into a slash command.
                try out.append(a, rest[0]);
                rest = rest[1..];
            }
        }
        try out.appendSlice(a, rest);
        if (!open and !block) break;
    }

    const literal = block or pasted;
    if (!std.unicode.utf8ValidateSlice(out.items) or std.mem.indexOfScalar(u8, out.items, 0) != null) return error.InvalidInput;
    if (literal) {
        // Do not forward text that looks like an attempted local API-key
        // login to a model simply because it came via the clipboard.
        var lines = std.mem.splitScalar(u8, out.items, '\n');
        while (lines.next()) |item| {
            const text = std.mem.trimStart(u8, item, " \t");
            if (text.len > 6 and std.mem.eql(u8, text[0..6], "/login") and std.ascii.isWhitespace(text[6]))
                return error.CredentialsInPaste;
        }
    }
    return .{ .text = try out.toOwnedSlice(a), .literal = literal };
}

test "manual blocks and bracketed paste preserve formatting and local command boundaries" {
    const a = std.testing.allocator;
    var r = Io.Reader.fixed("/paste\r\n  foo\n\n/quit\n/send\nbefore " ++ start ++ "/new\n/copy" ++ end ++ " after\nnormal");
    const one = try read(&r, a, null);
    defer a.free(one.text);
    try std.testing.expect(one.literal);
    try std.testing.expectEqualStrings("  foo\n\n/quit", one.text);
    const two = try read(&r, a, null);
    defer a.free(two.text);
    try std.testing.expect(two.literal);
    try std.testing.expectEqualStrings("before /new\n/copy after", two.text);
    const three = try read(&r, a, null);
    defer a.free(three.text);
    try std.testing.expect(!three.literal);
    try std.testing.expectEqualStrings("normal", three.text);
    try std.testing.expectError(error.EndOfStream, read(&r, a, null));
}

test "discard, fail closed on malformed framing, enforce one aggregate budget" {
    const a = std.testing.allocator;
    var cancel = Io.Reader.fixed("/paste\nfirst\n/cancel\n");
    const empty = try read(&cancel, a, null);
    defer a.free(empty.text);
    try std.testing.expectEqualStrings("", empty.text);
    var incomplete = Io.Reader.fixed(start ++ "never submit\nanother line");
    try std.testing.expectError(error.UnterminatedPaste, read(&incomplete, a, null));
    var nested = Io.Reader.fixed(start ++ start ++ "bad\n");
    try std.testing.expectError(error.InvalidPaste, read(&nested, a, null));
    var orphan = Io.Reader.fixed(end ++ "\n");
    try std.testing.expectError(error.InvalidPaste, read(&orphan, a, null));
    var many = Io.Reader.fixed("/paste\naaaa\nbbbb\n/send\n");
    try std.testing.expectError(error.LineTooLong, readBounded(&many, a, null, 14));
    var secret = Io.Reader.fixed("/paste\n /login demo fixture\n/send\n");
    try std.testing.expectError(error.CredentialsInPaste, read(&secret, a, null));
}
