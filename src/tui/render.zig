//! Format tool calls and assistant messages for the terminal.
const std = @import("std");
const Io = std.Io;
const ansi = @import("ansi.zig");

/// When true, suppress terminal writes (used by unit tests to avoid pipe deadlock).
var silent: bool = false;

pub fn setSilent(v: bool) void {
    silent = v;
}

var color: bool = false;

pub fn setColor(enabled: bool) void {
    color = enabled;
}

/// Only for protocol JSON and trusted renderer control sequences. A failed
/// pipe must never reroute a private transcript to the diagnostic channel.
pub fn writeAll(io: Io, bytes: []const u8) !void {
    if (!silent) try Io.File.stdout().writeStreamingAll(io, bytes);
}

pub fn safeText(writer: *Io.Writer, bytes: []const u8) !void {
    var start: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        const b = bytes[i];
        if (b == '\t' or b == '\n' or (b >= 0x20 and b < 0x7f)) {
            i += 1;
            continue;
        }
        var count: usize = 1;
        if (b >= 0x80) {
            const n = std.unicode.utf8ByteSequenceLength(b) catch 0;
            if (n > 0 and n <= bytes.len - i) {
                if (std.unicode.utf8Decode(bytes[i..][0..n])) |cp| {
                    count = n;
                    // Preserve normal Unicode, including combining marks.
                    if (cp >= 0xa0 and !(cp >= 0x202a and cp <= 0x202e) and !(cp >= 0x2066 and cp <= 0x2069)) {
                        i += n;
                        continue;
                    }
                } else |_| {}
            }
        }
        try writer.writeAll(bytes[start..i]);
        if (b != '\r' or i + 1 >= bytes.len or bytes[i + 1] != '\n') try writer.writeAll("\u{fffd}");
        i += count;
        start = i;
    }
    try writer.writeAll(bytes[start..]);
}

pub fn writeText(io: Io, bytes: []const u8) !void {
    if (silent) return;
    var buf: [4096]u8 = undefined;
    var stdout: Io.File.Writer = .initStreaming(.stdout(), io, &buf);
    try safeText(&stdout.interface, bytes);
    try stdout.interface.flush();
}

pub fn printLine(io: Io, text: []const u8) !void {
    try writeText(io, text);
    try writeAll(io, "\n");
}

fn styled(io: Io, style: []const u8, text: []const u8) !void {
    if (color) try writeAll(io, style);
    try writeText(io, text);
    if (color) try writeAll(io, ansi.reset);
}

fn preview(bytes: []const u8, limit: usize) []const u8 {
    var end = @min(limit, bytes.len);
    while (end > 0 and end < bytes.len and (bytes[end] & 0xc0) == 0x80) end -= 1;
    return bytes[0..end];
}

pub fn renderHeader(io: Io, version: []const u8, context_count: usize, skills_count: usize) !void {
    var buf: [512]u8 = undefined;
    const line = try std.fmt.bufPrint(&buf, " coding agent {s}  context={d} skills={d}", .{
        version, context_count, skills_count,
    });
    try styled(io, ansi.bold, "pi (pi-zig)");
    try printLine(io, line);
}

pub fn renderToolCall(io: Io, name: []const u8, args: []const u8) !void {
    try styled(io, ansi.bold ++ ansi.cyan, preview(name, 80));
    try writeAll(io, " ");
    try styled(io, ansi.dim, preview(args, 120));
    try writeAll(io, if (args.len > 120) " …\n" else "\n");
}

pub fn renderToolResult(io: Io, name: []const u8, content: []const u8, is_error: bool) !void {
    _ = name;
    try styled(io, if (is_error) ansi.red else ansi.green, if (is_error) "✗ tool error" else "✓ tool ok");
    try writeAll(io, "\n");
    try printLine(io, preview(content, 400));
    if (content.len > 400) try printLine(io, "…");
}

pub fn renderAssistant(io: Io, text: []const u8) !void {
    if (text.len != 0) try printLine(io, text);
}

test "terminal output filters controls, C1, bidi, invalid bytes and keeps Unicode" {
    var out = Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try safeText(&out.writer, "\x1b]52;\x07\u{9b}\u{202e}!\r\ntest\t☃\xff");
    try std.testing.expectEqualStrings("�]52;���!\ntest\t☃�", out.written());
    try std.testing.expectEqualStrings("tag", preview("tag☃", 5));
    try std.testing.expectEqualStrings("tag☃", preview("tag☃!", 6));
}
