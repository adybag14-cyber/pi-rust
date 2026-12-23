//! Deliberate local clipboard operations. OSC 52 writes and gated Windows
//! PNG reads have separate permissions. No subprocess or terminal query.
const std = @import("std");
const builtin = @import("builtin");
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

pub fn eligibleText(text: []const u8) bool {
    if (text.len == 0 or text.len > max_text_bytes) return false;
    const view = std.unicode.Utf8View.init(text) catch return false;
    var chars = view.iterator();
    while (chars.nextCodepoint()) |cp| {
        if ((cp < 0x20 and cp != '\n' and cp != '\r' and cp != '\t') or
            (cp >= 0x7f and cp <= 0x9f) or (cp >= 0x202a and cp <= 0x202e) or
            (cp >= 0x2066 and cp <= 0x2069)) return false;
    }
    return true;
}

fn encoded(a: std.mem.Allocator, text: []const u8) !?[]u8 {
    if (!eligibleText(text)) return null;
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

/// This read is separate from the existing OSC 52 write permission. It is
/// supported only in a direct Windows console that explicitly opts in.
pub fn imagePasteAllowed(terminal: bool, opt_in: ?[]const u8, kind: ?[]const u8, remote_or_multiplexed: bool) bool {
    return builtin.os.tag == .windows and allowed(terminal, opt_in, kind, remote_or_multiplexed);
}

const WindowsPng = struct {
    const Handle = std.os.windows.HANDLE;
    extern "user32" fn RegisterClipboardFormatW(name: [*:0]const u16) callconv(.winapi) u32;
    extern "user32" fn IsClipboardFormatAvailable(format: u32) callconv(.winapi) i32;
    extern "user32" fn OpenClipboard(window: ?Handle) callconv(.winapi) i32;
    extern "user32" fn CloseClipboard() callconv(.winapi) i32;
    extern "user32" fn GetClipboardData(format: u32) callconv(.winapi) ?Handle;
    extern "kernel32" fn GlobalLock(block: Handle) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GlobalUnlock(block: Handle) callconv(.winapi) i32;
    extern "kernel32" fn GlobalSize(block: Handle) callconv(.winapi) usize;

    fn readPNG(a: std.mem.Allocator) !?[]u8 {
        const png = @import("../ai/png_resize.zig");
        const format = RegisterClipboardFormatW(std.unicode.utf8ToUtf16LeStringLiteral("PNG"));
        if (format == 0) return error.ClipboardUnavailable;
        if (IsClipboardFormatAvailable(format) == 0) return null;
        if (OpenClipboard(null) == 0) return error.ClipboardUnavailable;
        defer _ = CloseClipboard();
        const block = GetClipboardData(format) orelse return null;
        const size = GlobalSize(block);
        if (size == 0 or size > png.byte_limit) return error.PngLimitExceeded;
        const locked = GlobalLock(block) orelse return error.ClipboardUnavailable;
        defer _ = GlobalUnlock(block);
        const borrowed: [*]const u8 = @ptrCast(locked);
        const length = try png.clipboardPngLength(borrowed[0..size]);
        // The system owns the handle. Copy only the admitted PNG, never
        // unrelated memory after IEND, and release before decoding.
        return try a.dupe(u8, borrowed[0..length]);
    }
};

/// Never called on startup or by a model. Invoke only after a configured
/// local user gesture and keep the returned sanitized bytes for review.
pub fn captureLocalPng(a: std.mem.Allocator, explicit_consent: bool) !?[]u8 {
    if (!explicit_consent) return null;
    if (comptime builtin.os.tag == .windows) {
        const raw = (try WindowsPng.readPNG(a)) orelse return null;
        defer {
            std.crypto.secureZero(u8, raw);
            a.free(raw);
        }
        return try @import("../ai/png_resize.zig").canonicalClipboardPng(a, raw);
    }
    return null;
}

test "clipboard image capture has a separate local opt-in and never opens while denied" {
    const t = std.testing;
    try t.expect(!imagePasteAllowed(false, "1", "xterm-256color", false));
    try t.expect(!imagePasteAllowed(true, null, "xterm-256color", false));
    try t.expect(!imagePasteAllowed(true, "1", "xterm-256color", true));
    try t.expect(!imagePasteAllowed(true, "1", "tmux-256color", false));
    try t.expectEqual(builtin.os.tag == .windows, imagePasteAllowed(true, "1", "xterm-256color", false));
    try t.expect((try captureLocalPng(t.allocator, false)) == null);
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
