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
    quote_border: ?Span = null,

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
        if (color) {
            if (self.quote_border) |border| {
                try write(w, text[0..border.start], base);
                try write(w, text[border.start..border.end], border.style);
                start = border.end;
            }
        }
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
                const legacy_end = (std.mem.indexOfScalarPos(u8, text, i, 0x60) orelse break) + 1;
                // Only an actual multi-backtick opener can opt into matching
                // runs here. Adjacent legacy single spans share closing and
                // opening runs; don't treat a leftover suffix as a new opener.
                i = if (text[i] == 0x60 and (start == 0 or text[start - 1] != 0x60))
                    linkedCodeEnd(text, start) orelse legacy_end
                else
                    legacy_end;
            }
            line.add(start, i, p.mdCode);
        } else if (c == '[') {
            const split = std.mem.indexOfPos(u8, text, i, "](") orelse break;
            const end = std.mem.indexOfScalarPos(u8, text, split + 2, ')') orelse break;
            line.add(start, split + 1, p.mdLink);
            const destination = line.used;
            line.add(split + 1, end + 1, p.mdLinkUrl);
            if (links and line.used != destination and (start == 0 or text[start - 1] != '!') and safeLinkTarget(text[split + 2 .. end])) {
                // Keep the chosen span and scan position even when its label closer is escaped.
                var label_end = split;
                while (label_end > i and text[label_end - 1] == '\\') label_end -= 1;
                if ((split - label_end) % 2 == 0)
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

fn angleDestination(text: []const u8, opening: usize) ?Destination {
    const start = opening + 1;
    const end = std.mem.indexOfScalarPos(u8, text, start, '>') orelse return null;
    if ((opening != 0 and text[opening - 1] == '<') or
        (end + 1 < text.len and text[end + 1] == '>')) return null;
    return if (safeLinkTarget(text[start..end])) .{ .start = start, .end = end } else null;
}

// A quote or list can start an indented code body after its marker.
fn plainAngleLine(body: []const u8) bool {
    if (body.len == 0) return true;
    if (body[0] == '>') return false;
    if (body.len > 1 and (body[1] == ' ' or body[1] == '\t') and
        (body[0] == '-' or body[0] == '+' or body[0] == '*')) return false;
    var n: usize = 0;
    while (n < @min(body.len, 9) and std.ascii.isDigit(body[n])) n += 1;
    return n == 0 or n + 1 >= body.len or (body[n] != '.' and body[n] != ')') or
        (body[n + 1] != ' ' and body[n + 1] != '\t');
}

/// Admit only an unambiguous line of the existing prose subset. Unknown
/// markup may continue on later lines, so its caller withholds only this
/// new link form for the rest of the answer.
fn addAngleLinks(line: *Line, style: []const u8, text: []const u8, decorate: bool) bool {
    if (text.len > max_line) return false;
    for (text) |byte| if ((byte < 0x20 and byte != '\t') or byte == 0x7f) return false;

    var targets: [128]Destination = undefined;
    const capacity = line.spans.len - line.used;
    var count: usize = 0;
    var slot: usize = 0;
    var bold_end: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const start = i;
        const byte = text[i];
        i += 1;
        switch (byte) {
            '\\' => {
                if (i < text.len) i += 1;
            },
            '\x60' => i = linkedCodeEnd(text, start) orelse return false,
            '*' => {
                if (start >= bold_end and i < text.len and text[i] == '*') {
                    const end = std.mem.indexOfPos(u8, text, i + 1, "**") orelse return false;
                    bold_end = end + 2;
                    i += 1;
                }
            },
            '[' => {
                // The old span pass may accept more syntax. Only a simple
                // complete label and known safe destination prove closure here.
                const split = std.mem.indexOfPos(u8, text, i, "](") orelse return false;
                const end = std.mem.indexOfScalarPos(u8, text, split + 2, ')') orelse return false;
                if (std.mem.indexOfAny(u8, text[i..split], "[]<>\\\x60") != null or
                    !safeLinkTarget(text[split + 2 .. end])) return false;
                i = end + 1;
            },
            '~' => {
                // An opener within a list/quote isn't a recognized outer fence.
                if (std.mem.startsWith(u8, text[start..], "~~~")) return false;
            },
            '<' => {
                const target = angleDestination(text, start) orelse return false;
                i = target.end + 1;
                if (!decorate or count == capacity) continue;
                // Existing spans have priority, including over angle text
                // containing an old style delimiter.
                while (slot < line.used and line.spans[slot].end <= start) slot += 1;
                if (slot < line.used and line.spans[slot].start < i) continue;
                targets[count] = target;
                count += 1;
            },
            else => {},
        }
    }

    // Commit only after the whole line proves safe, without displacing any
    // old bracket, code or color span or putting its delimiters in the OSC.
    slot = 0;
    for (targets[0..count]) |target| {
        while (slot < line.used and line.spans[slot].end <= target.start) slot += 1;
        var j = line.used;
        while (j > slot) : (j -= 1) line.spans[j] = line.spans[j - 1];
        line.spans[slot] = .{ .start = target.start, .end = target.end, .style = style, .destination = target };
        line.used += 1;
        slot += 1;
    }
    return true;
}

pub const Formatter = struct {
    links: bool = false,
    fence: ?Fence = null,
    angle_links_withheld: bool = false,

    pub fn outsideCode(self: *const Formatter) bool {
        return self.fence == null;
    }

    fn standardFenceIndent(indent: []const u8) bool {
        if (indent.len > 3) return false;
        for (indent) |byte| if (byte != ' ') return false;
        return true;
    }

    pub fn classify(self: *Formatter, line: *Line, p: Palette, text: []const u8) void {
        // An opt-in must not retrospectively trust previously unexamined text.
        if (!self.links) self.angle_links_withheld = true;
        line.used = 0;
        line.base = "";
        line.code_body = false;
        line.quote_border = null;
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
            // Do not infer angle-link context from a legacy/ambiguous fence.
            if (self.links and (!standard_indent or text.len > max_line or
                (marker == '\x60' and std.mem.indexOfScalar(u8, body[n..], '\x60') != null)))
                self.angle_links_withheld = true;
            // Keep both admission and closing behavior for legacy indented
            // openers. Ordinary openers only close at ordinary indentation.
            self.fence = .{
                .marker = marker,
                .width = n,
                .syntax = language(body[n..]),
                .strict_closer_indent = standard_indent,
            };
            line.base = p.mdCodeBlockBorder;
        } else {
            prose(line, p, text, self.links);
            if (self.links and !self.angle_links_withheld) {
                const decorate = standard_indent and plainAngleLine(body);
                if (!addAngleLinks(line, p.mdLinkUrl, text, decorate)) self.angle_links_withheld = true;
            }
            if (p.mdQuoteBorder) |style| {
                if (standard_indent and text.len <= max_line and std.mem.startsWith(u8, body, "> ")) {
                    const start = text.len - body.len;
                    if (line.used == 0) {
                        // Enter the existing span draw path for a bare quote.
                        line.add(start, start + 1, style);
                    } else if (line.spans[0].start > start) {
                        // Do not displace any of the already classified inline spans.
                        line.quote_border = .{ .start = start, .end = start + 1, .style = style };
                    }
                }
            }
        }
    }
};

test "explicit Markdown quote border colors only the marker and keeps every inline span" {
    const t = std.testing;
    const normal: Palette = .{ .mdQuote = ansi.dim };
    var themed = normal;
    themed.mdQuoteBorder = ansi.yellow;
    var formatter: Formatter = .{};
    var line: Line = .{};
    var storage: [4096]u8 = undefined;
    var out = std.Io.Writer.fixed(&storage);

    const bare = "  > words";
    formatter.classify(&line, normal, bare);
    try t.expectEqual(@as(usize, 0), line.used);
    try line.draw(&out, bare);
    try t.expectEqualStrings(ansi.dim ++ bare ++ ansi.reset, out.buffered());
    formatter.classify(&line, themed, bare);
    try t.expectEqual(@as(usize, 1), line.used);
    out = std.Io.Writer.fixed(&storage);
    try line.draw(&out, bare);
    const indent = ansi.dim ++ "  " ++ ansi.reset;
    const quoted = ansi.dim ++ " words" ++ ansi.reset;
    try t.expectEqualStrings(indent ++ ansi.yellow ++ ">" ++ ansi.reset ++ quoted, out.buffered());
    out = std.Io.Writer.fixed(&storage);
    try line.drawWithColor(&out, bare, false);
    try t.expectEqualStrings(bare, out.buffered());

    var blank = normal;
    blank.mdQuoteBorder = "";
    formatter.classify(&line, blank, bare);
    out = std.Io.Writer.fixed(&storage);
    try line.draw(&out, bare);
    try t.expectEqualStrings(indent ++ ">" ++ quoted, out.buffered());

    const url = "https://docs.example.invalid/quote";
    const runs = "\x60x\x60 " ** 126;
    const dense = "> " ++ runs ++ "[note](" ++ url ++ ") and <" ++ url ++ ">";
    var old_formatter: Formatter = .{ .links = true };
    var new_formatter: Formatter = .{ .links = true };
    var old_line: Line = .{};
    old_formatter.classify(&old_line, normal, dense);
    new_formatter.classify(&line, themed, dense);
    try t.expectEqual(@as(usize, 128), old_line.used);
    try t.expectEqual(old_line.used, line.used);
    try t.expectEqualDeep(old_line.spans[0..old_line.used], line.spans[0..line.used]);
    try t.expectEqual(old_formatter.angle_links_withheld, new_formatter.angle_links_withheld);

    var old_storage: [4096]u8 = undefined;
    var old_out = std.Io.Writer.fixed(&old_storage);
    out = std.Io.Writer.fixed(&storage);
    try old_line.draw(&old_out, dense);
    try line.draw(&out, dense);
    const old_lead = ansi.dim ++ "> " ++ ansi.reset;
    const new_lead = ansi.yellow ++ ">" ++ ansi.reset ++ ansi.dim ++ " " ++ ansi.reset;
    try t.expect(std.mem.startsWith(u8, old_out.buffered(), old_lead));
    try t.expect(std.mem.startsWith(u8, out.buffered(), new_lead));
    try t.expectEqualStrings(old_out.buffered()[old_lead.len..], out.buffered()[new_lead.len..]);
    out = std.Io.Writer.fixed(&storage);
    try line.drawWithColor(&out, dense, false);
    const bracket_wire = link_open ++ url ++ link_separate ++ url ++ link_close;
    try t.expectEqualStrings("> " ++ runs ++ "[note](" ++ bracket_wire ++ ") and <" ++ url ++ ">", out.buffered());

    for ([_][]const u8{ ">bare", ">\ttab", "    > code-like indent", "\\> escaped", "> " ++ ("x" ** max_line) }) |literal| {
        formatter.classify(&line, themed, literal);
        try t.expectEqual(@as(usize, 0), line.used);
        try t.expect(line.quote_border == null);
    }
    formatter.classify(&line, themed, "~~~text");
    formatter.classify(&line, themed, "> inside a fence");
    try t.expect(line.code_body and line.quote_border == null);
    try t.expectEqual(@as(usize, 0), line.used);
    out = std.Io.Writer.fixed(&storage);
    try line.draw(&out, "> inside a fence");
    try t.expectEqualStrings("> inside a fence", out.buffered());
}

test "color-only Markdown keeps complete inline code across differing backtick runs" {
    const Probe = struct {
        fn verify(text: []const u8, colored: []const u8, links: bool) !void {
            var formatter: Formatter = .{ .links = links };
            var line: Line = .{};
            formatter.classify(&line, .{ .mdCode = ansi.cyan }, text);
            var colored_storage: [256]u8 = undefined;
            var plain_storage: [256]u8 = undefined;
            var colored_writer = std.Io.Writer.fixed(&colored_storage);
            var plain_writer = std.Io.Writer.fixed(&plain_storage);
            try line.drawWithColor(&colored_writer, text, true);
            try line.drawWithColor(&plain_writer, text, false);
            try std.testing.expectEqualStrings(colored, colored_writer.buffered());
            try std.testing.expectEqualStrings(text, plain_writer.buffered());
        }
    };
    const short = "\x60single\x60";
    const long = "\x60\x60inside \x60 [literal](local)\x60\x60";
    const longer_inside = "\x60\x60one\x60\x60\x60two\x60\x60";
    const left = "\x60one\x60";
    const right = "\x60two\x60";
    const pair = "\x60\x60";
    for ([_]bool{ false, true }) |links| {
        try Probe.verify("before " ++ short ++ " after", "before " ++ ansi.cyan ++ short ++ ansi.reset ++ " after", links);
        try Probe.verify("before " ++ long ++ " and **bold**.", "before " ++ ansi.cyan ++ long ++ ansi.reset ++ " and " ++ ansi.bold ++ "**bold**" ++ ansi.reset ++ ".", links);
        try Probe.verify("before " ++ longer_inside ++ " after", "before " ++ ansi.cyan ++ longer_inside ++ ansi.reset ++ " after", links);
    }
    try Probe.verify(
        "before " ++ left ++ right ++ " after",
        "before " ++ ansi.cyan ++ left ++ ansi.reset ++ ansi.cyan ++ right ++ ansi.reset ++ " after",
        false,
    );
    try Probe.verify(
        "before " ++ left ++ right ++ " after",
        "before " ++ ansi.cyan ++ left ++ right ++ ansi.reset ++ " after",
        true,
    );
    try Probe.verify(
        "before " ++ left ++ pair ++ "two" ++ pair ++ " after",
        "before " ++ ansi.cyan ++ left ++ ansi.reset ++ ansi.cyan ++ pair ++ ansi.reset ++ "two" ++ ansi.cyan ++ pair ++ ansi.reset ++ " after",
        false,
    );
    const incomplete = "before \x60\x60unclosed";
    try Probe.verify(incomplete, "before " ++ ansi.cyan ++ "\x60\x60" ++ ansi.reset ++ "unclosed", false);
    try Probe.verify(incomplete, incomplete, true);
}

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

test "escaped Markdown label closers retain literal spans without OSC attachment" {
    const t = std.testing;
    const url = "https://caption.example.invalid/item";
    const later = "https://later.example.invalid/item";
    const osc = link_open ++ url ++ link_separate ++ url ++ link_close;
    const odd = "prefix [note\x5c](" ++ url ++ ") suffix";
    const three = "prefix [note\x5c\x5c\x5c](" ++ url ++ ") suffix";
    const later_split = "prefix [note\x5c](" ++ url ++ ") tail](" ++ later ++ ") suffix";
    const Fixture = struct { input: []const u8, expected: []const u8 };
    for ([_]Fixture{
        .{ .input = "prefix [note](" ++ url ++ ") suffix", .expected = "prefix [note](" ++ osc ++ ") suffix" },
        .{ .input = "prefix [note\x5c\x5c](" ++ url ++ ") suffix", .expected = "prefix [note\x5c\x5c](" ++ osc ++ ") suffix" },
        .{ .input = odd, .expected = odd },
        .{ .input = three, .expected = three },
        .{ .input = later_split, .expected = later_split },
    }) |fixture| {
        var formatter: Formatter = .{ .links = true };
        var line: Line = .{};
        formatter.classify(&line, .{}, fixture.input);
        if (std.mem.eql(u8, fixture.input, fixture.expected)) {
            var legacy: Formatter = .{};
            var old_line: Line = .{};
            legacy.classify(&old_line, .{}, fixture.input);
            try t.expectEqual(@as(usize, 2), line.used);
            try t.expectEqualDeep(old_line.spans[0..old_line.used], line.spans[0..line.used]);
        }
        var out = std.Io.Writer.Allocating.init(t.allocator);
        defer out.deinit();
        try line.drawWithColor(&out.writer, fixture.input, false);
        try t.expectEqualStrings(fixture.expected, out.written());
    }
}

fn expectAngleWire(fmt: *Formatter, text: []const u8, expected: []const u8) !void {
    var line: Line = .{};
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    fmt.classify(&line, .{}, text);
    try line.drawWithColor(&out.writer, text, false);
    try std.testing.expectEqualStrings(expected, out.written());
}

test "explicit Markdown angle links keep punctuation outside each bounded OSC pair" {
    const first = "https://docs.example.invalid/a?q=12#part";
    const second = "http://other.example.invalid/path";
    const first_osc = link_open ++ first ++ link_separate ++ first ++ link_close;
    const second_osc = link_open ++ second ++ link_separate ++ second ++ link_close;
    const input = "Read (<" ++ first ++ ">), [old](" ++ second ++ ") and <" ++ second ++ "> later.";
    var off: Formatter = .{};
    try expectAngleWire(&off, input, input);

    var on: Formatter = .{ .links = true };
    try expectAngleWire(&on, input, "Read (<" ++ first_osc ++ ">), [old](" ++ second_osc ++ ") and <" ++ second_osc ++ "> later.");

    // Keep 126 existing code spans and both existing bracket spans.
    const dense = "<" ++ first ++ "> " ++ ("\x60x\x60 " ** 126) ++ "[old](" ++ second ++ ")";
    try expectAngleWire(&on, dense, "<" ++ first ++ "> " ++ ("\x60x\x60 " ** 126) ++ "[old](" ++ second_osc ++ ")");

    // A valid URL must not steal an existing bold span.
    const overlap = "<https://docs.example.invalid/a**b**c>";
    var previous: Formatter = .{};
    var current: Formatter = .{ .links = true };
    var old_line: Line = .{};
    var new_line: Line = .{};
    previous.classify(&old_line, .{}, overlap);
    current.classify(&new_line, .{}, overlap);
    var old_buf: [256]u8 = undefined;
    var new_buf: [256]u8 = undefined;
    var old_wire = std.Io.Writer.fixed(&old_buf);
    var new_wire = std.Io.Writer.fixed(&new_buf);
    try old_line.draw(&old_wire, overlap);
    try new_line.draw(&new_wire, overlap);
    try std.testing.expectEqualStrings(old_wire.buffered(), new_wire.buffered());
}

test "ambiguous Markdown angle text stays literal inside and after opaque syntax" {
    const url = "https://docs.example.invalid/a";
    const angle = "<" ++ url ++ ">";
    const linked = "<" ++ link_open ++ url ++ link_separate ++ url ++ link_close ++ ">";
    for ([_][]const u8{
        "\\" ++ angle,
        "<" ++ angle ++ ">",
        angle ++ ">",
        "<unfinished " ++ angle,
        "<" ++ url,
        url,
        "    " ++ angle,
        "\t" ++ angle,
        "\x60" ++ angle ++ "\x60",
        "\x60\x60" ++ angle ++ "\x60\x60",
        "**unclosed " ++ angle,
        "![inside " ++ angle ++ "](" ++ url ++ ")",
        "![image](" ++ angle ++ ")",
        "[caption](" ++ angle ++ ")",
        "<a href=\"" ++ url ++ "\">raw</a>",
        "<div>" ++ angle ++ "</div>",
        "(" ++ angle ++ " <unfinished)",
        "<file:///tmp/unused>",
        "<mailto:nobody@example.invalid>",
        "<https://name@docs.example.invalid/a>",
        "<http://127.0.0.1/a>",
        "<https://docs.example.invalid/a%20b>",
        "<https://docs.example.invalid/" ++ ("q" ** 1024) ++ ">",
        ("x" ** max_line) ++ angle,
    }) |literal| {
        var fmt: Formatter = .{ .links = true };
        try expectAngleWire(&fmt, literal, literal);
    }
    var controls: Formatter = .{ .links = true };
    try expectAngleWire(&controls, "<" ++ url ++ "\x07>", "<" ++ url ++ "\u{fffd}>");

    const opaque_cases = [_][]const []const u8{
        &.{ "<div>", angle, "</div>", angle },
        &.{ "<!-- start", angle, "-->", angle },
        &.{ "\x60unfinished code", angle, "closing\x60", angle },
        &.{ "**unfinished emphasis", angle, "closing**", angle },
        &.{ "![unfinished image", angle, "](image.png)", angle },
        &.{ "> ~~~", "> " ++ angle, "> ~~~", angle },
    };
    for (opaque_cases) |lines| {
        var fmt: Formatter = .{ .links = true };
        for (lines) |literal| try expectAngleWire(&fmt, literal, literal);
    }

    // Keeping a legacy bracket link doesn't grant authority to a new angle.
    var blocked: Formatter = .{ .links = true };
    try expectAngleWire(&blocked, "<div>", "<div>");
    try expectAngleWire(&blocked, "</div>", "</div>");
    try expectAngleWire(&blocked, "[old](" ++ url ++ ") " ++ angle, "[old](" ++ link_open ++ url ++ link_separate ++ url ++ link_close ++ ") " ++ angle);

    var container: Formatter = .{ .links = true };
    try expectAngleWire(&container, ">     " ++ angle, ">     " ++ angle);
    try expectAngleWire(&container, "-     " ++ angle, "-     " ++ angle);
    try expectAngleWire(&container, "1.     " ++ angle, "1.     " ++ angle);
    try expectAngleWire(&container, angle, linked);

    var fenced: Formatter = .{ .links = true };
    try expectAngleWire(&fenced, "~~~", "~~~");
    try expectAngleWire(&fenced, angle, angle);
    try expectAngleWire(&fenced, "~~~", "~~~");
    try expectAngleWire(&fenced, angle, linked);
    var legacy_fence: Formatter = .{ .links = true };
    for ([_][]const u8{ "    ~~~", "<div>", "    ~~~", angle }) |literal|
        try expectAngleWire(&legacy_fence, literal, literal);
    var ambiguous_fence: Formatter = .{ .links = true };
    for ([_][]const u8{ "\x60\x60\x60lang\x60", "<div>", "\x60\x60\x60", angle }) |literal|
        try expectAngleWire(&ambiguous_fence, literal, literal);
    var previously_off: Formatter = .{};
    try expectAngleWire(&previously_off, "<div>", "<div>");
    previously_off.links = true;
    try expectAngleWire(&previously_off, angle, angle);
    var separate_answer: Formatter = .{ .links = true };
    try expectAngleWire(&separate_answer, angle, linked);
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
