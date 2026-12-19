//! Deliberate, terminal-local OSC 52 clipboard writes only. Never reads
//! clipboard state, launches a process, or sends a terminal capability query.
const std = @import("std");
const Io = std.Io;
const render = @import("render.zig");

const max_text_bytes = 24 * 1024;
const start = "\x1b]52;c;";
const end = "\x1b\\";

pub fn allowed(terminal: bool, opt_in: ?[]const u8, kind: ?[]const u8, remote_or_multiplexed: bool) bool {
    const term = kind orelse "";
    return terminal and !remote_or_multiplexed and std.mem.eql(u8, opt_in orelse "", "1") and
        !std.mem.eql(u8, term, "dumb") and !std.mem.startsWith(u8, term, "screen") and
        !std.mem.startsWith(u8, term, "tmux");
}

fn encoded(a: std.mem.Allocator, text: []const u8) !?[]u8 {
    if (text.len == 0 or text.len > max_text_bytes) return null;
    const view = std.unicode.Utf8View.init(text) catch return null;
    var chars = view.iterator();
    while (chars.nextCodepoint()) |cp| {
        if ((cp < 0x20 and cp != '\n' and cp != '\r' and cp != '\t') or
            (cp >= 0x7f and cp <= 0x9f) or (cp >= 0x202a and cp <= 0x202e) or
            (cp >= 0x2066 and cp <= 0x2069)) return null;
    }
    const encoder = std.base64.standard.Encoder;
    const size = encoder.calcSize(text.len);
    const out = try a.alloc(u8, start.len + size + end.len);
    @memcpy(out[0..start.len], start);
    _ = encoder.encode(out[start.len..][0..size], text);
    @memcpy(out[start.len + size ..], end);
    return out;
}

pub fn send(a: std.mem.Allocator, io: Io, text: []const u8) !bool {
    const out = (try encoded(a, text)) orelse return false;
    defer a.free(out);
    try render.writeAll(io, out);
    return true;
}

test "terminal clipboard encodes only bounded valid plain text and never sends untrusted raw bytes" {
    const t = std.testing;
    const a = t.allocator;
    const code = (try encoded(a, "a\n\xcf\x80")) orelse return error.NoClipboardPayload;
    defer a.free(code);
    try t.expectEqualStrings("\x1b]52;c;YQrPgA==\x1b\\", code);
    try t.expect((try encoded(a, "\x1b]52;unsafe")) == null);
    try t.expect((try encoded(a, "\x00")) == null);
    try t.expect((try encoded(a, "\xff")) == null);
    try t.expect((try encoded(a, "a\u{202e}b")) == null);
    try t.expect((try encoded(a, "")) == null);
    const too_long = try a.alloc(u8, max_text_bytes + 1);
    defer a.free(too_long);
    @memset(too_long, 'a');
    try t.expect((try encoded(a, too_long)) == null);
}

test "terminal clipboard is disabled by default and cannot be triggered on a redirected or remote transport" {
    const t = std.testing;
    try t.expect(allowed(true, "1", "xterm-256color", false));
    try t.expect(!allowed(true, null, "xterm-256color", false));
    try t.expect(!allowed(true, "true", "xterm-256color", false));
    try t.expect(!allowed(false, "1", "xterm-256color", false));
    try t.expect(!allowed(true, "1", "xterm-256color", true));
    try t.expect(!allowed(true, "1", "tmux-256color", false));
    try t.expect(!allowed(true, "1", "dumb", false));
}
