//! Small searchable VT selector. Selection returns the original index, not
//! a label interpreted as a slash command. Only used on a real fullscreen tty.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Keyboard = @import("terminal.zig").Keyboard;
const render = @import("render.zig");
const editor = @import("editor.zig");
const Key = @import("keys.zig").Key;

const page = 3;

const Menu = struct {
    labels: []const []const u8,
    matches: []usize,
    count: usize = 0,
    pos: usize = 0,
    query: [128]u8 = undefined,
    len: usize = 0,

    fn filter(self: *Menu) void {
        self.pos = 0;
        self.count = 0;
        for (self.labels, 0..) |label, i| {
            if (self.len > 0 and std.ascii.indexOfIgnoreCase(label, self.query[0..self.len]) == null) continue;
            self.matches[self.count] = i;
            self.count += 1;
        }
    }

    fn draw(self: Menu, writer: *Io.Writer, width: usize) !void {
        var head: [200]u8 = undefined;
        const prefix = try std.fmt.bufPrint(&head, "[{d}/{d}] Filter: {s}", .{ if (self.count == 0) @as(usize, 0) else self.pos + 1, self.count, self.query[0..self.len] });
        try line(writer, prefix, width, false);
        const first = @min(self.pos -| 1, self.count -| page);
        for (first..first + page) |i| {
            try writer.writeByte('\n');
            try line(writer, if (i < self.count) self.labels[self.matches[i]] else "", width, i == self.pos and self.count > 0);
        }
    }

    // Labels may come from untrusted imported sessions. Strip controls even
    // on narrow terminals; never split a UTF-8 scalar across frames.
    fn line(w: *Io.Writer, label: []const u8, width: usize, active: bool) !void {
        try w.writeAll("\r\x1b[2K");
        if (width <= 4) return;
        try w.writeAll(if (active) "> " else "  ");
        var cells: usize = @min(width - 3, 240);
        var i: usize = 0;
        while (i < label.len and cells > 0) {
            const b = label[i];
            const n = std.unicode.utf8ByteSequenceLength(b) catch 1;
            if (n > label.len - i) break;
            const cost: usize = if (b >= 0x80 or b < 0x20 or b == 0x7f) 2 else 1;
            if (cost > cells) break;
            if (b <= 0x20) try w.writeByte(' ') else try render.safeText(w, label[i..][0..n]);
            cells -= cost;
            i += n;
        }
    }

    fn choose(self: *Menu, a: Allocator, reader: *Io.Reader, io: ?Io, width: usize, initial: usize) !?usize {
        self.filter();
        self.pos = @min(initial, self.count -| 1);
        var first = true;
        while (true) {
            if (io) |channel| {
                var buf: [4096]u8 = undefined;
                var writer = Io.Writer.fixed(&buf);
                if (!first) try writer.print("\x1b[{d}A", .{page});
                try self.draw(&writer, width);
                try render.writeAll(channel, writer.buffered());
                first = false;
            }
            const b = try reader.takeByte();
            switch (b) {
                3, 4 => return null,
                '\r', '\n' => if (self.count > 0) return self.matches[self.pos],
                0x15 => {
                    self.len = 0;
                    self.filter();
                },
                8, 127 => {
                    self.len -|= 1;
                    while (self.len > 0 and self.query[self.len] & 0xc0 == 0x80) self.len -= 1;
                    self.filter();
                },
                0x1b, '\t', 0x10, 0x0e => {
                    var shortcut: ?Key = null;
                    const action: editor.Action = switch (b) {
                        0x1b => try editor.escape(reader, &shortcut),
                        0x10 => .older,
                        else => .newer,
                    };
                    switch (action) {
                        .older => self.pos = if (self.pos == 0) self.count -| 1 else self.pos - 1,
                        .newer => self.pos = if (self.pos + 1 >= self.count) 0 else self.pos + 1,
                        .home => self.pos = 0,
                        .end => self.pos = self.count -| 1,
                        .paste => {
                            // Consume the entire block. A pasted Enter must
                            // neither confirm a choice nor start a new task.
                            const discarded = try editor.pasted(reader, a, 8 * 1024 * 1024);
                            a.free(discarded);
                        },
                        else => {},
                    }
                },
                else => {
                    if (b < 0x20) continue;
                    const n = std.unicode.utf8ByteSequenceLength(b) catch return error.InvalidInput;
                    var bytes: [4]u8 = undefined;
                    bytes[0] = b;
                    for (bytes[1..n]) |*v| v.* = try reader.takeByte();
                    if (!std.unicode.utf8ValidateSlice(bytes[0..n])) return error.InvalidInput;
                    if (self.len + n > self.query.len) continue;
                    @memcpy(self.query[self.len..][0..n], bytes[0..n]);
                    self.len += n;
                    self.filter();
                },
            }
        }
    }
};

pub fn select(a: Allocator, io: Io, reader: *Io.Reader, title: []const u8, labels: []const []const u8, initial: usize) !?usize {
    if (labels.len == 0) {
        try render.printLine(io, "No matching entries.");
        return null;
    }
    const matches = try a.alloc(usize, labels.len);
    defer a.free(matches);
    var menu = Menu{ .labels = labels, .matches = matches };
    const keyboard = Keyboard.enter(io) orelse return error.PickerUnavailable;
    var restore = true;
    defer if (restore) keyboard.restore() catch {};
    try render.printLine(io, title);
    try render.printLine(io, "Type to filter | Up/Down | Enter select | Ctrl+C cancel");
    const choice = try menu.choose(a, reader, io, keyboard.columns, initial);
    keyboard.restore() catch return error.TerminalRestoreFailed;
    restore = false;
    try render.writeAll(io, "\n");
    return choice;
}

test "picker searches by original index, handles Unicode edits and ignores pasted keys" {
    var indices: [4]usize = undefined;
    var menu = Menu{ .labels = &.{ "alpha", "two - bravo", "two - charlie", "delta" }, .matches = &indices };
    var r = Io.Reader.fixed("TwO\u{03bb}\x7f\x1b[B\x1b[200~\r/quit\x1b[201~\r");
    try std.testing.expectEqual(@as(?usize, 2), try menu.choose(std.testing.allocator, &r, null, 80, 0));
    var q = Io.Reader.fixed("\x15\x1b[A\r");
    try std.testing.expectEqual(@as(?usize, 3), try menu.choose(std.testing.allocator, &q, null, 80, 0));
    var cancel = Io.Reader.fixed("zz\r\x03");
    try std.testing.expectEqual(@as(?usize, null), try menu.choose(std.testing.allocator, &cancel, null, 80, 1));
}

test "picker renders only owned frame controls, clips labels and contains line breaks" {
    const bad = "a\nb\tc\x1b[2J\u{202e} hidden";
    var indices: [1]usize = undefined;
    var menu = Menu{ .labels = &.{bad}, .matches = &indices };
    menu.filter();
    var buf: [256]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try menu.draw(&w, 60);
    const text = w.buffered();
    try std.testing.expectEqual(@as(usize, 3), std.mem.countScalar(u8, text, '\n'));
    try std.testing.expect(std.mem.indexOf(u8, text, "a b c") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\x1b[2J") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\u{202e}") == null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
}
