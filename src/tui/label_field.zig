//! Bounded, literal metadata input for a real local picker.
//! This reader has no command dispatcher, prompt history, completion,
//! network, clipboard or tool access. A rejected edit retains terminal
//! input until an explicit local submit/cancel boundary.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const editor = @import("editor.zig");
const grapheme = @import("grapheme.zig");
const keymap = @import("keys.zig");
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

    const PaintWindow = struct { first: usize, caret: usize, end: usize };

    fn paintWindow(text: []const u8, logical_caret: usize, width: usize) PaintWindow {
        const room = @min(width -| 5, 200);
        var first = logical_caret -| (room / 4);
        while (first < logical_caret and text[first] & 0xc0 == 0x80) first += 1;
        var end = @min(text.len, first + room / 2);
        while (end > first and end < text.len and text[end] & 0xc0 == 0x80) end -= 1;

        // Shrink the old byte window to complete clusters, keeping full
        // context for the boundary check and never borrowing more room.
        const whole_first = grapheme.ceil(text, first);
        const whole_end = if (grapheme.boundary(text, end)) end else grapheme.previous(text, end);
        if (whole_first >= whole_end) return .{ .first = whole_first, .caret = whole_first, .end = whole_first };
        const clipped = @min(logical_caret, whole_end);
        // Inserting a scalar can join the neighbours around the real caret.
        // Snap only the painted position, not the editor's byte offset.
        const caret = if (clipped <= whole_first)
            whole_first
        else if (grapheme.boundary(text, clipped))
            clipped
        else
            grapheme.previous(text, clipped);
        return .{ .first = whole_first, .caret = caret, .end = whole_end };
    }

    fn paint(self: Field, io: ?Io, width: usize) !void {
        const t = io orelse return;
        var storage: [928]u8 = undefined;
        var w = Io.Writer.fixed(&storage);
        const text = self.buf[0..self.len];
        try w.writeAll("\r\x1b[2K> ");
        if (self.masked) {
            try w.writeAll("[label not displayed]");
        } else {
            const visible = paintWindow(text, self.at, width);
            try render.safeText(&w, text[visible.first..visible.caret]);
            try w.writeAll("\x1b[s");
            try render.safeText(&w, text[visible.caret..visible.end]);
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

fn cancelField(io: ?Io) !Result {
    if (io) |t| try render.writeAll(t, "\r\x1b[2K\r\n");
    return .cancelled;
}

fn submitField(field: *const Field, a: Allocator, io: ?Io, original: []const u8) !Result {
    if (io) |t| try render.writeAll(t, "\r\x1b[2K\r\n");
    if (field.tainted or field.masked) return .rejected;
    const draft = field.buf[0..field.len];
    if (std.mem.eql(u8, draft, original)) return .unchanged;
    const value = trim(draft);
    if (containsLogin(value) or (value.len > 0 and !validLabel(value))) return .rejected;
    if (std.mem.eql(u8, value, original)) return .unchanged;
    return .{ .value = try a.dupe(u8, value) };
}

pub fn read(a: Allocator, reader: *Io.Reader, io: ?Io, width: usize, original: []const u8) !Result {
    return readWithPickerKeys(a, reader, io, width, original, null);
}

/// Existing selector aliases do not replace raw Enter/Ctrl+C/EOF, change
/// literal editing, or grant a general editor/application action.
pub fn readWithPickerKeys(a: Allocator, reader: *Io.Reader, io: ?Io, width: usize, original: []const u8, aliases: ?*const keymap.PickerMoveBindings) !Result {
    return readField(a, reader, io, width, original, aliases, null);
}

/// Only an ordinary owned tree label or its internal summary instructions
/// can pass the already admitted bounded Escape timeout and selector aliases.
/// Shared rename and other literal fields continue using read above.
pub fn readOwnedTree(a: Allocator, reader: *Io.Reader, io: ?Io, width: usize, original: []const u8, aliases: *const keymap.PickerMoveBindings, escape_timeout_ms: ?u16) !Result {
    return readField(a, reader, io, width, original, aliases, escape_timeout_ms);
}

fn readField(a: Allocator, reader: *Io.Reader, io: ?Io, width: usize, original: []const u8, aliases: ?*const keymap.PickerMoveBindings, escape_timeout_ms: ?u16) !Result {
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
            3, 4 => return cancelField(io),
            '\r', '\n' => return submitField(&field, a, io, original),
            0x01 => field.at = 0,
            0x05 => field.at = field.len,
            0x15 => {
                field.len = 0;
                field.at = 0;
            },
            0x08, 0x7f => if (field.at != 0) field.remove(grapheme.previous(field.buf[0..field.len], field.at), field.at),
            0x1b => {
                if (escape_timeout_ms) |timeout| {
                    if (io) |channel| switch (try @import("terminal.zig").waitOwnedForkEscapeByte(reader, channel, timeout)) {
                        .expired => return cancelField(io),
                        // A buffered or readable sequence (including a split
                        // CSI or paste prefix) still belongs to the decoder.
                        // Unavailable input must keep its old EOF/read result.
                        .readable, .closed_or_unavailable => {},
                    };
                }
                var shortcut: ?keymap.Key = null;
                const action = editor.escape(reader, &shortcut) catch |err| switch (err) {
                    error.InvalidInput, error.InvalidPaste => {
                        field.tainted = true;
                        continue;
                    },
                    else => return err,
                };
                if (aliases) |map| if (shortcut) |key| switch (key) {
                    .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => {
                        if (map.get(key)) |choice| switch (choice) {
                            .@"tui.select.confirm" => return submitField(&field, a, io, original),
                            .@"tui.select.cancel" => return cancelField(io),
                            else => {},
                        };
                    },
                    else => {},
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

test "owned tree label F-key aliases share the reserved submit and cancel validation" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const map = try keymap.Bindings.parse(arena.allocator(), "{\"tui.select.confirm\":[\"f6\",\"f8\"],\"tui.select.cancel\":\"f7\"}");
    const disabled = try keymap.Bindings.parse(arena.allocator(), "{\"tui.select.confirm\":[],\"tui.select.cancel\":[]}");
    const f6 = "\x1b[17~";
    const f7 = "\x1b[18~";
    const f8 = "\x1b[19~";
    for ([_]struct {
        keys: []const u8,
        binding: enum { mapped, disabled, legacy } = .mapped,
        original: []const u8 = "old",
        tag: std.meta.Tag(Result),
        value: []const u8 = "",
    }{
        .{ .keys = "\x15  /quit  " ++ f6, .tag = .value, .value = "/quit" },
        .{ .keys = "\x15second alias" ++ f8, .tag = .value, .value = "second alias" },
        .{ .keys = "\x15discard" ++ f7, .tag = .cancelled },
        .{ .keys = f6, .tag = .unchanged },
        .{ .keys = "\x15" ++ f6, .tag = .value, .value = "" },
        .{ .keys = "\x15\x1b[200~new\r" ++ f6 ++ "\x03\x1b[201~" ++ f6, .tag = .rejected },
        .{ .keys = "\x15\xff" ++ f6, .tag = .rejected },
        .{ .keys = f6, .original = "bad\nlabel", .tag = .rejected },
        .{ .keys = "\x15raw save\r", .tag = .value, .value = "raw save" },
        .{ .keys = "\x15raw cancel\x03", .tag = .cancelled },
        .{ .keys = "\x15raw eof\x04", .tag = .cancelled },
        .{ .keys = "\x15disabled" ++ f6 ++ f7 ++ "\r", .binding = .disabled, .tag = .value, .value = "disabled" },
        .{ .keys = "\x15unchanged legacy" ++ f6 ++ f7 ++ "\x03", .binding = .legacy, .tag = .cancelled },
    }) |scenario| {
        var reader = Io.Reader.fixed(try std.mem.concat(arena.allocator(), u8, &.{ scenario.keys, "Z" }));
        const aliases: ?*const keymap.PickerMoveBindings = switch (scenario.binding) {
            .mapped => &map.picker_moves,
            .disabled => &disabled.picker_moves,
            .legacy => null,
        };
        const result = try readWithPickerKeys(t.allocator, &reader, null, 80, scenario.original, aliases);
        defer if (result == .value) t.allocator.free(result.value);
        try t.expectEqual(scenario.tag, std.meta.activeTag(result));
        if (result == .value) try t.expectEqualStrings(scenario.value, result.value);
        try t.expectEqual(@as(u8, 'Z'), try reader.takeByte());
    }
}

test "owned tree label Escape readiness preserves decoding paste aliases and unavailable input" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const map = try keymap.Bindings.parse(arena.allocator(), "{\"tui.select.confirm\":\"f6\",\"tui.select.cancel\":\"f7\"}");
    const f6 = "\x1b[17~";
    const f7 = "\x1b[18~";
    for ([_]?u16{ null, 10, 35 }) |timeout| {
        var complete = Io.Reader.fixed("\x15LABEL-ESC-ONE!\x1b[Dx\x05\x1b[Dy\x05" ++ f6 ++ "Z");
        const value = try readOwnedTree(t.allocator, &complete, null, 80, "old", &map.picker_moves, timeout);
        try t.expect(value == .value);
        defer t.allocator.free(value.value);
        try t.expectEqualStrings("LABEL-ESC-ONExy!", value.value);
        try t.expectEqualStrings("Z", complete.buffered());
        var pasted = Io.Reader.fixed("\x1b[200~/quit\r\x1b" ++ f6 ++ "\x03\x1b[201~" ++ f6 ++ "Z");
        try t.expect((try readOwnedTree(t.allocator, &pasted, null, 80, "old", &map.picker_moves, timeout)) == .rejected);
        try t.expectEqualStrings("Z", pasted.buffered());
        var cancelled = Io.Reader.fixed("\x15discard" ++ f7 ++ "Z");
        try t.expect((try readOwnedTree(t.allocator, &cancelled, null, 80, "old", &map.picker_moves, timeout)) == .cancelled);
        try t.expectEqualStrings("Z", cancelled.buffered());
        // Without an owned terminal channel there is no timeout witness.
        // EOF after a partial sequence must never become cancellation.
        var unavailable = Io.Reader.fixed("\x1b");
        try t.expectError(error.EndOfStream, readOwnedTree(t.allocator, &unavailable, null, 80, "old", &map.picker_moves, timeout));
    }
    var legacy = Io.Reader.fixed("\x1b");
    try t.expectError(error.EndOfStream, read(t.allocator, &legacy, null, 80, "old"));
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

test "label paint clips complete graphemes without changing the logical caret" {
    const t = std.testing;
    const combined = "e\u{301}xy";
    try t.expect(validLabel(combined));
    const too_short = Field.paintWindow(combined, 0, 7);
    try t.expectEqualStrings("", combined[too_short.first..too_short.end]);
    const whole = Field.paintWindow(combined, 0, 11);
    try t.expectEqualStrings("e\u{301}", combined[whole.first..whole.end]);
    const no_leading_mark = Field.paintWindow(combined, 3, 13);
    try t.expectEqualStrings("xy", combined[no_leading_mark.first..no_leading_mark.end]);
    try t.expectEqual(@as(usize, 3), no_leading_mark.caret);

    const separate = "x\u{1f469}\u{1f680}y";
    const joiner = "\u{200d}";
    try t.expect(validLabel(separate) and scalarAllowed(joiner));
    var joined_field: Field = .{};
    joined_field.insert(separate);
    joined_field.at = grapheme.next(joined_field.buf[0..joined_field.len], 1);
    joined_field.insert(joiner);
    const joined = joined_field.buf[0..joined_field.len];
    try t.expectEqualStrings("x\u{1f469}\u{200d}\u{1f680}y", joined);
    const logical = joined_field.at;
    try t.expectEqual(@as(usize, 8), logical);
    try t.expect(!grapheme.boundary(joined, logical));
    const layout = Field.paintWindow(joined, logical, 80);
    try t.expectEqualStrings("x", joined[layout.first..layout.caret]);
    try t.expectEqualStrings("\u{1f469}\u{200d}\u{1f680}y", joined[layout.caret..layout.end]);
    try t.expectEqual(logical, joined_field.at);
    const narrow = Field.paintWindow(joined, 1, 15);
    try t.expectEqualStrings("x", joined[narrow.first..narrow.end]);

    const long_cluster = "xe" ++ ("\u{301}" ** 126) ++ "yz";
    try t.expectEqual(@as(usize, limit), long_cluster.len);
    try t.expect(validLabel(long_cluster));
    const no_fit = Field.paintWindow(long_cluster, 100, 1000);
    try t.expect(no_fit.first == no_fit.caret and no_fit.caret == no_fit.end);
    try t.expect(grapheme.boundary(long_cluster, no_fit.first));
    const ascii = Field.paintWindow("0123456789", 5, 13);
    try t.expectEqual(Field.PaintWindow{ .first = 3, .caret = 5, .end = 7 }, ascii);
    const capped = Field.paintWindow("a" ** limit, 100, 1000);
    try t.expectEqual(Field.PaintWindow{ .first = 50, .caret = 100, .end = 150 }, capped);
}
