//! Bounded terminal-only presentation. Keep the original markup and all
//! ordinary text. Only validated visible terminal targets can carry optional OSC 8.
const std = @import("std");
const ansi = @import("ansi.zig");
const Palette = @import("theme.zig").Palette;
const safeText = @import("render.zig").safeText;
pub const mermaid = @import("mermaid.zig");

const Syntax = enum { plain, c_like, python, json, shell };
const Fence = struct { marker: u8, width: usize, syntax: Syntax, strict_closer_indent: bool };
const Destination = struct { start: usize, end: usize };
const Span = struct { start: usize, end: usize, style: []const u8, destination: ?Destination = null };
const link_open = "\x1b]8;;";
const link_separate = "\x1b\\";
pub const link_close = "\x1b]8;;\x1b\\";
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
        return self.drawWithColor(w, text, true);
    }

    pub fn drawWithColor(self: *const Line, w: *std.Io.Writer, text: []const u8, color: bool) !void {
        var start: usize = 0;
        const base = if (color) self.base else "";
        for (self.spans[0..self.used]) |span| {
            try write(w, text[start..span.start], base);
            const style = if (color) span.style else "";
            if (span.destination) |d| {
                const url = text[d.start..d.end];
                try write(w, text[span.start..d.start], style);
                if (style.len != 0) try w.writeAll(style);
                // The same validated bytes are both visible and the target.
                // Labels, punctuation and trailing content are never clickable.
                try w.writeAll(link_open);
                try w.writeAll(url);
                try w.writeAll(link_separate);
                try w.writeAll(url);
                try w.writeAll(link_close);
                if (style.len != 0) try w.writeAll(ansi.reset);
                try write(w, text[d.end..span.end], style);
            } else try write(w, text[span.start..span.end], style);
            start = span.end;
        }
        try write(w, text[start..], base);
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

/// A deliberately small visible subset, not a general URL parser. Refuse
/// credentials, address literals, percent encodings, terminal controls and
/// ambiguous host punctuation. Opening a link remains a host terminal action.
fn safeLinkTarget(url: []const u8) bool {
    if (url.len > 1024) return false;
    const path_at: usize = if (std.mem.startsWith(u8, url, "https://")) 8 else if (std.mem.startsWith(u8, url, "http://")) 7 else return false;
    const rest = url[path_at..];
    const host_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const host = rest[0..host_end];
    if (host.len == 0 or host.len > 253 or std.mem.indexOfScalar(u8, host, '.') == null) return false;
    var labels = std.mem.splitScalar(u8, host, '.');
    var top: []const u8 = "";
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63 or !std.ascii.isAlphanumeric(label[0]) or
            !std.ascii.isAlphanumeric(label[label.len - 1])) return false;
        for (label) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
        top = label;
    }
    if (top.len < 2) return false;
    for (top) |c| if (!std.ascii.isAlphabetic(c)) return false;
    for (rest[host_end..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-._~/?:#&=+,!$*;'", c) == null) return false;
    }
    return true;
}

fn linkedCodeEnd(text: []const u8, start: usize) ?usize {
    var first = start;
    while (first < text.len and text[first] == 0x60) first += 1;
    var at = first;
    while (std.mem.indexOfScalarPos(u8, text, at, 0x60)) |opening| {
        at = opening;
        while (at < text.len and text[at] == 0x60) at += 1;
        if (at - opening == first - start) return at;
    }
    return null;
}

fn prose(line: *Line, p: Palette, text: []const u8, links: bool) void {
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
            if (links) {
                i = linkedCodeEnd(text, start) orelse break;
            } else {
                i = (std.mem.indexOfScalarPos(u8, text, i, 0x60) orelse break) + 1;
            }
            line.add(start, i, p.mdCode);
        } else if (c == '[') {
            const split = std.mem.indexOfPos(u8, text, i, "](") orelse break;
            const end = std.mem.indexOfScalarPos(u8, text, split + 2, ')') orelse break;
            line.add(start, split + 1, p.mdLink);
            const destination = line.used;
            line.add(split + 1, end + 1, p.mdLinkUrl);
            if (links and line.used != destination and (start == 0 or text[start - 1] != '!') and safeLinkTarget(text[split + 2 .. end])) {
                line.spans[destination].destination = .{ .start = split + 2, .end = end };
            }
            i = end + 1;
        } else if (c == '*' and i < text.len and text[i] == '*') {
            const end = std.mem.indexOfPos(u8, text, i + 1, "**") orelse break;
            i = end + 2;
            line.add(start, i, ansi.bold);
        }
    }
}

pub const Formatter = struct {
    links: bool = false,
    fence: ?Fence = null,

    pub fn outsideCode(self: *const Formatter) bool {
        return self.fence == null;
    }

    fn standardFenceIndent(indent: []const u8) bool {
        if (indent.len > 3) return false;
        for (indent) |byte| if (byte != ' ') return false;
        return true;
    }

    pub fn classify(self: *Formatter, line: *Line, p: Palette, text: []const u8) void {
        line.used = 0;
        line.base = "";
        line.code_body = false;
        const body = std.mem.trimStart(u8, text, " \t");
        const standard_indent = standardFenceIndent(text[0 .. text.len - body.len]);
        const marker: u8 = if (body.len == 0) 0 else body[0];
        var n: usize = 0;
        if (marker == '`' or marker == '~') {
            while (n < body.len and body[n] == marker) n += 1;
        }
        if (self.fence) |f| {
            if ((!f.strict_closer_indent or standard_indent) and marker == f.marker and
                n >= f.width and std.mem.trim(u8, body[n..], " \t\r").len == 0)
            {
                line.base = p.mdCodeBlockBorder;
                self.fence = null;
            } else {
                line.code_body = true;
                source(line, p, f.syntax, text);
            }
        } else if (n >= 3) {
            // Keep both admission and closing behavior for legacy indented
            // openers. Ordinary openers only close at ordinary indentation.
            self.fence = .{
                .marker = marker,
                .width = n,
                .syntax = language(body[n..]),
                .strict_closer_indent = standard_indent,
            };
            line.base = p.mdCodeBlockBorder;
        } else prose(line, p, text, self.links);
    }
};

test "explicit Markdown URL links are visible bounded and closed independently" {
    const t = std.testing;
    const url = "https://docs.example.invalid/a?q=12#part";
    const literal = "[note](" ++ url ++ ")!";
    var formatter: Formatter = .{};
    var line: Line = .{};
    var out = std.Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    formatter.classify(&line, .{}, literal);
    try line.drawWithColor(&out.writer, literal, false);
    try t.expectEqualStrings(literal, out.written());

    const without_controls = [_][]const u8{
        "ftp://docs.example.invalid/a",         "https://name@docs.example.invalid/a",    "https://docs.example.invalid:1234/a",
        "https://docs.example.invalid/a%20b",   "https://docs.example.invalid/a b",       "http://127.0.0.1/a",
        "https://docs.example.invalid/a\\b",    "https://docs.example.invalid/a\x1b",     "https://docs.example.invalid/a\x07",
        "https://docs.example.invalid/a\u{9d}", "https://docs.example.invalid/a\u{202e}", "https://docs.example.invalid/a\x00",
        "https://../a",                         "https://a..invalid/a",                   "https://docs.example.invalid/" ++ ("q" ** 1024),
    };
    for (without_controls) |not_a_target| try t.expect(!safeLinkTarget(not_a_target));
    try t.expect(safeLinkTarget(url));
    try t.expect(safeLinkTarget("http://test.example.invalid/a-1"));
    formatter.links = true;
    var linked = std.Io.Writer.Allocating.init(t.allocator);
    defer linked.deinit();
    formatter.classify(&line, .{}, literal);
    try line.drawWithColor(&linked.writer, literal, false);
    try t.expectEqualStrings("[note](" ++ link_open ++ url ++ link_separate ++ url ++ link_close ++ ")!", linked.written());

    for ([_][]const u8{
        "\x60[note](" ++ url ++ ")\x60", "\x60\x60[note](" ++ url ++ ")\x60\x60",
        "\x60\x60[note](" ++ url ++ ")", "![image](" ++ url ++ ")",
        "\\[escaped](" ++ url ++ ")",    "[local](file:///tmp/not-used)",
        "~~~",                           "[fenced](" ++ url ++ ")",
        "~~~",
    }) |fixture| {
        var plain = std.Io.Writer.Allocating.init(t.allocator);
        defer plain.deinit();
        formatter.classify(&line, .{}, fixture);
        try line.drawWithColor(&plain.writer, fixture, false);
        try t.expectEqualStrings(fixture, plain.written());
    }
}

test "ordinary Markdown fences ignore over-indented closing markers without linking code" {
    const url = "https://docs.example.invalid/a";
    const literal = "[note](" ++ url ++ ")!";
    const Probe = struct {
        fn verify(fmt: *Formatter, text: []const u8, code: bool, outside: bool, expected: []const u8) !void {
            var line: Line = .{};
            fmt.classify(&line, .{}, text);
            try std.testing.expectEqual(code, line.code_body);
            try std.testing.expectEqual(outside, fmt.outsideCode());
            var bytes: [256]u8 = undefined;
            var writer = std.Io.Writer.fixed(&bytes);
            try line.drawWithColor(&writer, text, false);
            try std.testing.expectEqualStrings(expected, writer.buffered());
        }
    };

    var ordinary: Formatter = .{ .links = true };
    const opening = "   \x60\x60\x60\x60zig";
    try Probe.verify(&ordinary, opening, false, false, opening);
    for ([_][]const u8{
        "\x60\x60\x60", // Same marker, too short.
        "~~~~", // Different marker.
        "\x60\x60\x60\x60 trailing", // Not a genuine closer.
        "    \x60\x60\x60\x60", // Looks like a closer inside a code sample.
        "\t\x60\x60\x60\x60\x60", // A leading tab is not ordinary indentation.
        literal,
    }) |text| try Probe.verify(&ordinary, text, true, false, text);
    const closing = "   \x60\x60\x60\x60\x60 \t";
    try Probe.verify(&ordinary, closing, false, true, closing);
    try Probe.verify(&ordinary, literal, false, true, "[note](" ++ link_open ++ url ++ link_separate ++ url ++ link_close ++ ")!");

    var legacy: Formatter = .{ .links = true };
    try Probe.verify(&legacy, "    ~~~zig", false, false, "    ~~~zig");
    try Probe.verify(&legacy, literal, true, false, literal);
    try Probe.verify(&legacy, "\t~~~", false, true, "\t~~~");
}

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
