//! Bounded terminal-only presentation. Keep the original markup and all
//! ordinary text. No model-supplied terminal controls or clickable links.
const std = @import("std");
const ansi = @import("ansi.zig");
const Palette = @import("theme.zig").Palette;
const safeText = @import("render.zig").safeText;

const Syntax = enum { plain, c_like, python, json, shell };
const Fence = struct { marker: u8, width: usize, syntax: Syntax };
const Span = struct { start: usize, end: usize, style: []const u8 };
const max_line = 8192;

pub const CodeIndent = struct {
    bytes: [24]u8 = @splat(0),
    len: u8 = 0,

    pub const standard: CodeIndent = parse("  ").?;

    /// Fixed printable ASCII only: invalid decoration must be inert.
    pub fn parse(value: []const u8) ?CodeIndent {
        if (value.len > 24) return null;
        for (value) |b| if (b < 0x20 or b > 0x7e) return null;
        var out: CodeIndent = .{};
        @memcpy(out.bytes[0..value.len], value);
        out.len = @intCast(value.len);
        return out;
    }

    pub fn text(self: *const CodeIndent) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// At most 128 spans and 8192 bytes of source on the styled path. A longer
/// line still renders in full using the underlying line colour.
pub const Line = struct {
    base: []const u8 = "",
    spans: [128]Span = undefined,
    used: usize = 0,
    code_body: bool = false,

    fn add(self: *Line, start: usize, end: usize, style: []const u8) void {
        if (end <= start or self.used >= self.spans.len) return;
        std.debug.assert(self.used == 0 or start >= self.spans[self.used - 1].end);
        self.spans[self.used] = .{ .start = start, .end = end, .style = style };
        self.used += 1;
    }

    fn write(w: *std.Io.Writer, text: []const u8, style: []const u8) !void {
        if (text.len == 0) return;
        if (style.len != 0) try w.writeAll(style);
        try safeText(w, text);
        if (style.len != 0) try w.writeAll(ansi.reset);
    }

    pub fn draw(self: *const Line, w: *std.Io.Writer, text: []const u8) !void {
        var start: usize = 0;
        for (self.spans[0..self.used]) |span| {
            try write(w, text[start..span.start], self.base);
            try write(w, text[span.start..span.end], span.style);
            start = span.end;
        }
        try write(w, text[start..], self.base);
    }
};

fn oneOf(word: []const u8, words: []const []const u8) bool {
    for (words) |candidate| if (std.mem.eql(u8, word, candidate)) return true;
    return false;
}

fn language(info: []const u8) Syntax {
    var it = std.mem.tokenizeAny(u8, info, " \t\r");
    const kind = it.next() orelse return .plain;
    if (oneOf(kind, &.{ "zig", "c", "cpp", "c++", "js", "javascript", "ts", "typescript", "rust", "rs", "java", "go", "cs", "swift" })) return .c_like;
    if (oneOf(kind, &.{ "py", "python", "python3" })) return .python;
    if (oneOf(kind, &.{ "sh", "bash", "shell", "zsh" })) return .shell;
    if (std.mem.eql(u8, kind, "json")) return .json;
    return .plain;
}

fn ident(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn source(line: *Line, p: Palette, syntax: Syntax, text: []const u8) void {
    line.base = p.mdCodeBlock;
    if (syntax == .plain or text.len > max_line) return;
    var i: usize = 0;
    while (i < text.len and line.used < line.spans.len) {
        const start = i;
        const c = text[i];
        i += 1;
        if ((syntax == .c_like and c == '/' and i < text.len and text[i] == '/') or
            ((syntax == .python or syntax == .shell) and c == '#'))
        {
            line.add(start, text.len, p.syntaxComment);
            break;
        }
        if (c == '"' or c == '\'' or c == '`') {
            while (i < text.len) {
                const q = text[i];
                i += 1;
                if (q == c) break;
                if (q == '\\' and i < text.len) i += 1;
            }
            line.add(start, i, p.syntaxString);
        } else if (std.ascii.isDigit(c)) {
            while (i < text.len and (ident(text[i]) or text[i] == '.')) i += 1;
            line.add(start, i, p.syntaxNumber);
        } else if (ident(c)) {
            while (i < text.len and ident(text[i])) i += 1;
            const word = text[start..i];
            if (oneOf(word, &.{
                "pub",    "const",  "var",    "let",   "fn",     "function", "def",   "class", "import",
                "from",   "return", "if",     "else",  "elif",   "for",      "while", "break", "continue",
                "switch", "case",   "struct", "enum",  "union",  "test",     "as",    "in",    "await",
                "async",  "defer",  "try",    "catch", "throw",  "true",     "false", "null",  "True",
                "False",  "None",   "self",   "new",   "export", "match",    "impl",  "use",   "type",
            })) {
                line.add(start, i, p.syntaxKeyword);
            } else if (i < text.len and text[i] == '(') {
                line.add(start, i, p.syntaxFunction);
            } else if (std.ascii.isUpper(c) or oneOf(word, &.{ "u8", "u16", "u32", "u64", "usize", "i32", "i64", "f32", "f64", "bool", "void", "int" })) {
                line.add(start, i, p.syntaxType);
            }
        }
    }
}

fn prose(line: *Line, p: Palette, text: []const u8) void {
    const body = std.mem.trimStart(u8, text, " \t");
    if (body.len == 0) return;
    if (body[0] == '#') line.base = p.mdHeading;
    if (body[0] == '>') line.base = p.mdQuote;
    if (body.len > 1 and body[1] == ' ' and (body[0] == '-' or body[0] == '*' or body[0] == '+')) line.base = p.mdListBullet;
    if (text.len > max_line) return;
    var i: usize = 0;
    while (i < text.len and line.used < line.spans.len) {
        const start = i;
        const c = text[i];
        i += 1;
        if (c == '\\' and i < text.len) {
            i += 1;
        } else if (c == '`') {
            const end = std.mem.indexOfScalarPos(u8, text, i, '`') orelse break;
            i = end + 1;
            line.add(start, i, p.mdCode);
        } else if (c == '[') {
            const split = std.mem.indexOfPos(u8, text, i, "](") orelse break;
            const end = std.mem.indexOfScalarPos(u8, text, split + 2, ')') orelse break;
            line.add(start, split + 1, p.mdLink);
            line.add(split + 1, end + 1, p.mdLinkUrl);
            i = end + 1;
        } else if (c == '*' and i < text.len and text[i] == '*') {
            const end = std.mem.indexOfPos(u8, text, i + 1, "**") orelse break;
            i = end + 2;
            line.add(start, i, ansi.bold);
        }
    }
}

pub const Formatter = struct {
    fence: ?Fence = null,

    pub fn classify(self: *Formatter, line: *Line, p: Palette, text: []const u8) void {
        line.used = 0;
        line.base = "";
        line.code_body = false;
        const body = std.mem.trimStart(u8, text, " \t");
        const marker: u8 = if (body.len == 0) 0 else body[0];
        var n: usize = 0;
        if (marker == '`' or marker == '~') {
            while (n < body.len and body[n] == marker) n += 1;
        }
        if (self.fence) |f| {
            if (marker == f.marker and n >= f.width and std.mem.trim(u8, body[n..], " \t\r").len == 0) {
                line.base = p.mdCodeBlockBorder;
                self.fence = null;
            } else {
                line.code_body = true;
                source(line, p, f.syntax, text);
            }
        } else if (n >= 3) {
            self.fence = .{ .marker = marker, .width = n, .syntax = language(body[n..]) };
            line.base = p.mdCodeBlockBorder;
        } else prose(line, p, text);
    }
};

test "only fenced code bodies are marked for terminal indentation" {
    var formatter: Formatter = .{};
    var line: Line = .{};
    const palette: Palette = .{};
    const input = [_][]const u8{ "plain text", "~~~~zig", "const n = 1;", "", "~~~", "~~~ trailing", "~~~~", "after", "\x60\x60\x60", "body", "\x60\x60\x60" };
    const expected = [_]bool{ false, false, true, true, true, true, false, false, false, true, false };
    for (input, expected) |text, active| {
        formatter.classify(&line, palette, text);
        try std.testing.expectEqual(active, line.code_body);
    }
}

test "Markdown keeps mixed fences, original text, escapes and capped spans" {
    const t = std.testing;
    var fmt: Formatter = .{};
    var line: Line = .{};
    fmt.classify(&line, .{}, "````zig");
    fmt.classify(&line, .{}, "```");
    try t.expect(fmt.fence != null);
    fmt.classify(&line, .{}, "~~~~");
    try t.expect(fmt.fence != null);
    const src = "const x = myFunc(\"// string\", 12); // note";
    fmt.classify(&line, .{}, src);
    try t.expectEqual(5, line.used);
    try t.expectEqualStrings("\"// string\"", src[line.spans[2].start..line.spans[2].end]);
    fmt.classify(&line, .{}, "````extra");
    try t.expect(fmt.fence != null);
    fmt.classify(&line, .{}, "````` ");
    try t.expect(fmt.fence == null);

    const text = "> **Пример** `42` [label](x)\x1b]52;input\x07";
    fmt.classify(&line, .{}, text);
    try t.expectEqual(4, line.used);
    var rendered = std.Io.Writer.Allocating.init(t.allocator);
    defer rendered.deinit();
    try line.draw(&rendered.writer, text);
    try t.expect(std.mem.indexOf(u8, rendered.written(), "\x1b]") == null);
    try t.expect(std.mem.indexOf(u8, rendered.written(), "**Пример**") != null);
    const dense = "`x`" ** 200;
    fmt.classify(&line, .{}, dense);
    try t.expectEqual(128, line.used);
    fmt.classify(&line, .{}, "`x`" ** 3000);
    try t.expectEqual(0, line.used);
}
