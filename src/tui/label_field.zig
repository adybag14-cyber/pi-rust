//! Bounded, literal metadata input for a real local picker.
//! This reader has no command dispatcher, prompt history, completion,
//! network, clipboard or tool access. A rejected edit retains terminal
//! input until an explicit local submit/cancel boundary.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const editor = @import("editor.zig");
const grapheme = @import("grapheme.zig");
const render = @import("render.zig");
const trim = @import("../agent/command_space.zig").trim;
const validLabel = @import("../agent/session.zig").validLabel;
const containsLogin = @import("../agent/transcript.zig").containsLogin;

pub const Result = union(enum) {
    cancelled,
    rejected,
    unchanged,
    value: []u8,
};

const limit = 256;
const stop = "\x1b[201~";

const Field = struct {
    buf: [limit]u8 = undefined,
    len: usize = 0,
    at: usize = 0,
    tainted: bool = false,
    masked: bool = false,

    fn insert(self: *Field, item: []const u8) void {
        if (item.len > limit - self.len) {
            self.tainted = true;
            return;
        }
        std.mem.copyBackwards(u8, self.buf[self.at + item.len .. self.len + item.len], self.buf[self.at..self.len]);
        @memcpy(self.buf[self.at..][0..item.len], item);
        self.at += item.len;
        self.len += item.len;
        self.masked = self.masked or containsLogin(self.buf[0..self.len]);
    }

    fn remove(self: *Field, from: usize, to: usize) void {
        std.mem.copyForwards(u8, self.buf[from .. self.len - (to - from)], self.buf[to..self.len]);
        self.len -= to - from;
        self.at = from;
    }

    fn paint(self: Field, io: ?Io, width: usize) !void {
        const t = io orelse return;
        // Render only safe scalars. Keep enough room for the suffix where
        // typing happens; clipping never splits a scalar.
        var storage: [928]u8 = undefined;
        var w = Io.Writer.fixed(&storage);
        const room = @min(width -| 5, 200);
        const text = self.buf[0..self.len];
        try w.writeAll("\r\x1b[2K> ");
        if (self.masked) {
            try w.writeAll("[label not displayed]");
        } else {
            var first = self.at -| (room / 4);
            while (first < self.at and self.buf[first] & 0xc0 == 0x80) first += 1;
            var end = @min(self.len, first + room / 2);
            while (end > first and end < self.len and self.buf[end] & 0xc0 == 0x80) end -= 1;
            const caret = @min(self.at, end);
            try render.safeText(&w, text[first..caret]);
            try w.writeAll("\x1b[s");
            try render.safeText(&w, text[caret..end]);
            try w.writeAll("\x1b[u");
        }
        try render.writeAll(t, w.buffered());
    }
};

fn scalarAllowed(value: []const u8) bool {
    // ASCII space may occur in a tentative draft; trim only on admission.
    return std.mem.eql(u8, value, " ") or validLabel(value);
}

fn discardPacket(reader: *Io.Reader) !void {
    // Keep the whole paste out of a metadata editor, including internal
    // Enter/ESC bytes. A constant-space automaton consumes it to its
    // terminal delimiter before ordinary keystrokes are read again.
    var matched: usize = 0;
    while (matched < stop.len) {
        const byte = try reader.takeByte();
        if (byte == stop[matched]) {
            matched += 1;
        } else {
            matched = @intFromBool(byte == stop[0]);
        }
    }
}

pub fn read(a: Allocator, reader: *Io.Reader, io: ?Io, width: usize, original: []const u8) !Result {
    var field: Field = .{};
    if (original.len > 0 and (!validLabel(original) or containsLogin(original))) {
        // Never show or mutate an imported label this field cannot safely edit.
        // Retain keyboard ownership until an explicit Enter or Cancel.
        field.tainted = true;
        field.masked = true;
    } else {
        field.insert(original);
    }
    try field.paint(io, width);
    var rune: [4]u8 = undefined;
    var used: usize = 0;
    var expected: usize = 0;
    while (true) {
        const b = try reader.takeByte();
        if (used != 0) {
            if (b & 0xc0 == 0x80) {
                rune[used] = b;
                used += 1;
                if (used == expected) {
                    if (scalarAllowed(rune[0..used])) field.insert(rune[0..used]) else field.tainted = true;
                    used = 0;
                    if (reader.bufferedLen() == 0) try field.paint(io, width);
                }
                continue;
            }
            // Do not swallow a real control key as part of invalid UTF-8.
            // The entire tentative edit will still fail closed on Enter.
            used = 0;
            field.tainted = true;
        }
        switch (b) {
            3, 4 => {
                if (io) |t| try render.writeAll(t, "\r\x1b[2K\r\n");
                return .cancelled;
            },
            '\r', '\n' => {
                if (io) |t| try render.writeAll(t, "\r\x1b[2K\r\n");
                if (field.tainted or field.masked) return .rejected;
                const draft = field.buf[0..field.len];
                if (std.mem.eql(u8, draft, original)) return .unchanged;
                const value = trim(draft);
                if (containsLogin(value) or (value.len > 0 and !validLabel(value))) return .rejected;
                if (std.mem.eql(u8, value, original)) return .unchanged;
                return .{ .value = try a.dupe(u8, value) };
            },
            0x01 => field.at = 0,
            0x05 => field.at = field.len,
            0x15 => {
                field.len = 0;
                field.at = 0;
            },
            0x08, 0x7f => if (field.at != 0) field.remove(grapheme.previous(field.buf[0..field.len], field.at), field.at),
            0x1b => {
                var shortcut: ?@import("keys.zig").Key = null;
                const action = editor.escape(reader, &shortcut) catch |err| switch (err) {
                    error.InvalidInput, error.InvalidPaste => {
                        field.tainted = true;
                        continue;
                    },
                    else => return err,
                };
                switch (action) {
                    .left => field.at = grapheme.previous(field.buf[0..field.len], field.at),
                    .right => field.at = grapheme.next(field.buf[0..field.len], field.at),
                    .home, .buffer_home => field.at = 0,
                    .end, .buffer_end => field.at = field.len,
                    .delete => if (field.at < field.len) field.remove(field.at, grapheme.next(field.buf[0..field.len], field.at)),
                    .paste => {
                        try discardPacket(reader);
                        field.tainted = true;
                    },
                    else => {},
                }
            },
            else => {
                if (b < 0x20) {
                    field.tainted = true;
                    continue;
                }
                expected = std.unicode.utf8ByteSequenceLength(b) catch {
                    field.tainted = true;
                    continue;
                };
                rune[0] = b;
                if (expected == 1) {
                    if (scalarAllowed(rune[0..1])) field.insert(rune[0..1]) else field.tainted = true;
                } else {
                    used = 1;
                }
            },
        }
        if (reader.bufferedLen() == 0) try field.paint(io, width);
    }
}

test "label field edits one UTF-8 grapheme without dispatching text" {
    const t = std.testing;
    var input = Io.Reader.fixed(" café\x1b[D\x7f\x1b[3~au lait\rZ");
    const result = try read(t.allocator, &input, null, 80, "");
    try t.expect(result == .value);
    defer t.allocator.free(result.value);
    try t.expectEqualStrings("caau lait", result.value);
    try t.expectEqual(@as(u8, 'Z'), try input.takeByte());
}

test "label field distinguishes cancel, unchanged, and explicit empty removal" {
    const t = std.testing;
    var cancel = Io.Reader.fixed("\x15new\x03Z");
    try t.expect((try read(t.allocator, &cancel, null, 80, "old")) == .cancelled);
    try t.expectEqual(@as(u8, 'Z'), try cancel.takeByte());
    var noop = Io.Reader.fixed("\r");
    try t.expect((try read(t.allocator, &noop, null, 80, "  old  ")) == .unchanged);
    var remove = Io.Reader.fixed("\x15\r");
    const removed = try read(t.allocator, &remove, null, 80, "old");
    try t.expect(removed == .value);
    defer t.allocator.free(removed.value);
    try t.expectEqual(@as(usize, 0), removed.value.len);
}

test "label field rejects an entire paste and accepts only the following local Enter" {
    const t = std.testing;
    var packet = Io.Reader.fixed("\x1b[200~first\r\x03inside\x1b[201~\x15good\rZ");
    try t.expect((try read(t.allocator, &packet, null, 80, "old")) == .rejected);
    try t.expectEqual(@as(u8, 'Z'), try packet.takeByte());
    var bad_utf8 = Io.Reader.fixed("\xc3\rZ");
    try t.expect((try read(t.allocator, &bad_utf8, null, 80, "")) == .rejected);
    try t.expectEqual(@as(u8, 'Z'), try bad_utf8.takeByte());
}

test "label field refuses over-budget and protected metadata without silent truncation" {
    const t = std.testing;
    const overflow = "x" ** 257 ++ "\rZ";
    var oversized = Io.Reader.fixed(overflow);
    const excessive = try read(t.allocator, &oversized, null, 80, "");
    defer if (excessive == .value) t.allocator.free(excessive.value);
    try t.expect(excessive == .rejected);
    try t.expectEqual(@as(u8, 'Z'), try oversized.takeByte());
    var refused = Io.Reader.fixed("\x15/login offline-fixture\x15clean\rZ");
    const protected = try read(t.allocator, &refused, null, 80, "old");
    defer if (protected == .value) t.allocator.free(protected.value);
    try t.expect(protected == .rejected);
    try t.expectEqual(@as(u8, 'Z'), try refused.takeByte());
}
