//! Streaming, paint-only indentation for the existing Markdown fence grammar.
//! This does not own the input stream, terminal, settings, or transcript.
const std = @import("std");
const CodeIndent = @import("markdown.zig").CodeIndent;

const max_held_closer_bytes = 8192;
const Fence = struct { marker: u8, width: usize, strict_indent: bool };

const Prefix = struct {
    phase: enum { leading, marks, tail, other } = .leading,
    spaces: u8 = 0,
    standard_indent: bool = true,
    marker: u8 = 0,
    width: usize = 0,

    fn tailSpace(byte: u8) bool {
        return byte == ' ' or byte == '\t' or byte == '\r';
    }

    fn feedByte(self: *Prefix, byte: u8) void {
        switch (self.phase) {
            .leading => {
                if (byte == ' ' or byte == '\t') {
                    if (byte == '\t' or self.spaces == 3) {
                        self.standard_indent = false;
                    } else {
                        self.spaces += 1;
                    }
                } else if (byte == 0x60 or byte == '~') {
                    self.marker = byte;
                    self.width = 1;
                    self.phase = .marks;
                } else self.phase = .other;
            },
            .marks => {
                if (byte == self.marker) {
                    self.width +|= 1;
                } else {
                    self.phase = if (tailSpace(byte)) .tail else .other;
                }
            },
            .tail => if (!tailSpace(byte)) {
                self.phase = .other;
            },
            .other => {},
        }
    }

    fn feed(self: *Prefix, bytes: []const u8) void {
        for (bytes) |byte| {
            if (self.phase == .other) break;
            self.feedByte(byte);
        }
    }

    fn mightClose(self: Prefix, fence: Fence) bool {
        if (fence.strict_indent and !self.standard_indent) return false;
        return switch (self.phase) {
            .leading => true,
            .marks => self.marker == fence.marker,
            .tail => self.marker == fence.marker and self.width >= fence.width,
            .other => false,
        };
    }

    fn closes(self: Prefix, fence: Fence) bool {
        return self.width >= fence.width and self.mightClose(fence);
    }
};

pub const Stream = struct {
    fence: ?Fence = null,
    prefix: Prefix = .{},
    mode: enum { pending, body, literal } = .pending,
    held: [max_held_closer_bytes]u8 = undefined,
    held_len: usize = 0,

    fn flushHeld(self: *Stream, out: anytype) !void {
        if (self.held_len != 0) try out.writeAll(self.held[0..self.held_len]);
        self.held_len = 0;
    }

    fn textPart(self: *Stream, out: anytype, bytes: []const u8, indent: []const u8) !void {
        const fence = self.fence orelse {
            self.prefix.feed(bytes);
            return out.writeAll(bytes);
        };
        switch (self.mode) {
            .body => return out.writeAll(bytes),
            .literal => {
                self.prefix.feed(bytes);
                return out.writeAll(bytes);
            },
            .pending => {},
        }
        for (bytes, 0..) |byte, i| {
            self.prefix.feedByte(byte);
            if (!self.prefix.mightClose(fence)) {
                self.mode = .body;
                try out.writeAll(indent);
                try self.flushHeld(out);
                return out.writeAll(bytes[i..]);
            }
            // An arbitrarily long would-be closer cannot keep an unbounded
            // buffer. Preserve this one line literally and still track it.
            if (self.held_len == self.held.len) {
                self.mode = .literal;
                self.prefix.feed(bytes[i + 1 ..]);
                try self.flushHeld(out);
                return out.writeAll(bytes[i..]);
            }
            self.held[self.held_len] = byte;
            self.held_len += 1;
        }
    }

    fn endLine(self: *Stream, out: anytype, indent: []const u8) !void {
        if (self.fence) |fence| {
            const closes = self.prefix.closes(fence);
            if (self.mode == .pending) {
                if (!closes) try out.writeAll(indent);
                try self.flushHeld(out);
            }
            if (closes) self.fence = null;
        } else if (self.prefix.width >= 3) {
            self.fence = .{
                .marker = self.prefix.marker,
                .width = self.prefix.width,
                .strict_indent = self.prefix.standard_indent,
            };
        }
        try out.writeAll("\n");
        self.prefix = .{};
        self.mode = .pending;
    }

    /// Indent only definite code-body lines; ordinary prose streams without
    /// waiting for a full line. Use the same selected indent for this lifetime.
    pub fn push(self: *Stream, out: anytype, text: []const u8, code_indent: CodeIndent) !void {
        const indent = code_indent.text();
        if (indent.len == 0) return out.writeAll(text);
        var rest = text;
        while (rest.len != 0) {
            const ending = std.mem.indexOfScalar(u8, rest, '\n');
            const n = ending orelse rest.len;
            try self.textPart(out, rest[0..n], indent);
            if (ending == null) break;
            try self.endLine(out, indent);
            rest = rest[n + 1 ..];
        }
    }

    /// On interruption, only accepted but not yet emitted bytes are released,
    /// literally. Never turn a failed end-of-stream into another code line.
    pub fn finish(self: *Stream, out: anytype, code_indent: CodeIndent, completed: bool) !void {
        if (self.held_len != 0) {
            if (completed and !self.prefix.closes(self.fence.?)) try out.writeAll(code_indent.text());
            try self.flushHeld(out);
        }
        self.fence = null;
        self.prefix = .{};
        self.mode = .pending;
    }
};

test "stream code indentation keeps collected fence rules at every split" {
    const indent = CodeIndent.parse("|> ").?;
    const cases = [_]struct { raw: []const u8, expected: []const u8 }{
        .{
            .raw = "before\r\n  \x60\x60\x60\x60zig\r\nalpha\r\n    \x60\x60\x60\x60\r\n~~~\r\n\r\n   \x60\x60\x60\x60 \r\nafter",
            .expected = "before\r\n  \x60\x60\x60\x60zig\r\n|> alpha\r\n|>     \x60\x60\x60\x60\r\n|> ~~~\r\n|> \r\n   \x60\x60\x60\x60 \r\nafter",
        },
        .{
            .raw = "\t~~~plain\nbeta\n    ~~~\nafter",
            .expected = "\t~~~plain\n|> beta\n    ~~~\nafter",
        },
        .{
            .raw = "~~~text\none\n~~~",
            .expected = "~~~text\n|> one\n~~~",
        },
    };
    var storage: [512]u8 = undefined;
    for (cases) |case| {
        for (0..case.raw.len + 1) |split| {
            var stream: Stream = .{};
            var out = std.Io.Writer.fixed(&storage);
            try stream.push(&out, case.raw[0..split], indent);
            try stream.push(&out, case.raw[split..], indent);
            try stream.finish(&out, indent, true);
            try std.testing.expectEqualStrings(case.expected, out.buffered());
            out = std.Io.Writer.fixed(&storage);
            try stream.push(&out, case.raw[0..split], .{});
            try stream.push(&out, case.raw[split..], .{});
            try stream.finish(&out, .{}, true);
            try std.testing.expectEqualStrings(case.raw, out.buffered());
        }
    }
}

test "stream code indentation passes overlong ambiguous lines and keeps fresh fence state" {
    const indent = CodeIndent.parse("|> ").?;
    const opener = "~~~text\n";
    const long = "~~~" ++ (" " ** max_held_closer_bytes);
    const raw = opener ++ long ++ "x\nbody\n" ++ long ++ "\nafter";
    const expected = opener ++ long ++ "x\n|> body\n" ++ long ++ "\nafter";
    var storage: [2 * max_held_closer_bytes + 128]u8 = undefined;
    for ([_]usize{ 0, opener.len + max_held_closer_bytes - 1, opener.len + max_held_closer_bytes, opener.len + max_held_closer_bytes + 1, raw.len }) |split| {
        var stream: Stream = .{};
        var out = std.Io.Writer.fixed(&storage);
        try stream.push(&out, raw[0..split], indent);
        try stream.push(&out, raw[split..], indent);
        try stream.finish(&out, indent, true);
        try std.testing.expectEqualStrings(expected, out.buffered());
    }
}

test "stream code indentation releases accepted pending bytes literally on interruption" {
    const indent = CodeIndent.parse("|> ").?;
    var stream: Stream = .{};
    var storage: [128]u8 = undefined;
    var out = std.Io.Writer.fixed(&storage);
    try stream.push(&out, "before\n~~~text\nbody", indent);
    try std.testing.expectEqualStrings("before\n~~~text\n|> body", out.buffered());
    try stream.push(&out, "\n~~", indent);
    try std.testing.expectEqualStrings("before\n~~~text\n|> body\n", out.buffered());
    try stream.finish(&out, indent, false);
    try std.testing.expectEqualStrings("before\n~~~text\n|> body\n~~", out.buffered());
    out = std.Io.Writer.fixed(&storage);
    try stream.push(&out, "fresh\n~~~text\n~~", indent);
    try stream.finish(&out, indent, true);
    try std.testing.expectEqualStrings("fresh\n~~~text\n|> ~~", out.buffered());
}

test "stream code indentation follows existing Mermaid projection without changing its input" {
    const indent = CodeIndent.parse("|> ").?;
    const raw = "~~~mermaid\nflowchart LR\nA --> B\n~~~\n~~~text\ncode\n~~~\nafter";
    const expected = "[A] --> [B]\n~~~text\n|> code\n~~~\nafter";
    var draft: [128]u8 = undefined;
    var result: [128]u8 = undefined;
    for (0..raw.len + 1) |split| {
        var mermaid: @import("mermaid.zig").Stream = .{};
        var projected = std.Io.Writer.fixed(&draft);
        var stream: Stream = .{};
        var out = std.Io.Writer.fixed(&result);
        try mermaid.push(&projected, raw[0..split], false);
        try stream.push(&out, projected.buffered(), indent);
        projected = std.Io.Writer.fixed(&draft);
        try mermaid.push(&projected, raw[split..], false);
        try mermaid.finish(&projected, false, true);
        try stream.push(&out, projected.buffered(), indent);
        try stream.finish(&out, indent, true);
        try std.testing.expectEqualStrings(expected, out.buffered());
    }
}
