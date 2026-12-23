//! Non-executable Markdown front matter for native prompt and skill resources.
//! Short scalar fields and description blocks only. Never evaluate tags,
//! commands, aliases, include files or arbitrary YAML expressions.
const std = @import("std");

pub const Document = struct {
    body: []const u8,
    name: ?[]const u8 = null,
    description: []const u8 = "",
    description_quoted: bool = false,
    argument_hint: ?[]const u8 = null,
    argument_hint_quoted: bool = false,
    manual_only: bool = false,
    has_description: bool = false,
    style: enum { plain, folded, literal } = .plain,

    /// Caller owns the returned description. Fold within paragraphs only;
    /// a literal block preserves line breaks. The result never splits UTF-8.
    pub fn describe(self: Document, a: std.mem.Allocator, limit: usize) ![]u8 {
        if (self.style == .plain) return a.dupe(u8, clip(self.description, limit));
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        var lines = std.mem.splitScalar(u8, self.description, '\n');
        var breaks: usize = 0;
        var base: ?usize = null;
        var prev_extra = false;
        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            const stripped = std.mem.trimStart(u8, line, " \t");
            if (stripped.len == 0) {
                if (out.items.len > 0) breaks += 1;
                continue;
            }
            const indent = line.len - stripped.len;
            if (base == null) base = indent;
            const extra = indent > base.?;
            if (out.items.len > 0) {
                if (self.style == .folded and !extra and !prev_extra and breaks == 0) {
                    try out.append(a, ' ');
                } else {
                    const n = if (self.style == .folded and !extra and !prev_extra) breaks else breaks + 1;
                    try out.appendNTimes(a, '\n', @min(n, limit - out.items.len));
                }
            }
            breaks = 0;
            prev_extra = extra;
            const body = line[@min(indent, base.?)..];
            const part = clip(body, limit - out.items.len);
            try out.appendSlice(a, part);
            if (part.len != body.len or out.items.len == limit) break;
        }
        return out.toOwnedSlice(a);
    }
};

fn clip(text: []const u8, limit: usize) []const u8 {
    if (text.len <= limit) return text;
    var end = limit;
    while (end > 0 and text[end] & 0xc0 == 0x80) end -= 1;
    return text[0..end];
}

/// A # is a comment only outside quotes and at a word boundary. Do not
/// treat quoted text, URLs or nested configuration as extra top-level fields.
fn withoutComment(text: []const u8) []const u8 {
    const t = std.mem.trim(u8, text, " \r\t");
    if (t.len == 0) return t;
    var quote: u8 = if (t[0] == '"' or t[0] == '\'') t[0] else 0;
    var i: usize = if (quote == 0) 0 else 1;
    while (i < t.len) : (i += 1) {
        if (quote != 0) {
            if (t[i] == '\\' and quote == '"' and i + 1 < t.len) {
                i += 1;
                continue;
            }
            if (t[i] == quote) {
                if (quote == '\'' and i + 1 < t.len and t[i + 1] == quote) {
                    i += 1;
                    continue;
                }
                quote = 0;
            }
        } else if (t[i] == '#' and (i == 0 or std.ascii.isWhitespace(t[i - 1]))) return std.mem.trimEnd(u8, t[0..i], " \t");
    }
    return t;
}

fn scalar(s: []const u8) []const u8 {
    const clean = withoutComment(s);
    if (clean.len >= 2 and (clean[0] == '"' or clean[0] == '\'') and clean[clean.len - 1] == clean[0]) return clean[1 .. clean.len - 1];
    return clean;
}

fn fallbackBodyDescription(line: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, line, " \r\t");
    // Keep skipping blank and hash-only lines, including mixed hash and space.
    if (std.mem.trim(u8, trimmed, " \r\t#").len == 0) return "";
    // Match Pi's blank-line test without trimming any selected summary.
    if (@import("../agent/command_space.zig").trim(trimmed).len == 0) return "";

    const candidate = std.mem.trimStart(u8, line, " ");
    if (line.len - candidate.len > 3) return trimmed;
    const after_open = std.mem.trimStart(u8, candidate, "#");
    const opening = candidate.len - after_open.len;
    if (opening == 0 or opening > 6 or after_open.len == 0) return trimmed;
    if (after_open[0] != ' ' and after_open[0] != '\t') return trimmed;

    const heading = std.mem.trim(u8, after_open, " \r\t");
    const before_close = std.mem.trimEnd(u8, heading, "#");
    if (before_close.len == heading.len or before_close.len == 0) return heading;
    const separator = before_close[before_close.len - 1];
    if (separator != ' ' and separator != '\t') return heading;
    return std.mem.trimEnd(u8, before_close, " \r\t");
}

// Borrow the same first usable line for both absent and non-string
// catalogue descriptions; do not rewrite the selected prompt body.
pub fn firstBodyDescription(raw: []const u8) ?[]const u8 {
    var body = std.mem.splitScalar(u8, raw, '\n');
    while (body.next()) |line| {
        const value = fallbackBodyDescription(line);
        if (value.len != 0) return value;
    }
    return null;
}

pub fn parse(raw: []const u8) Document {
    const source = if (std.mem.startsWith(u8, raw, "\xef\xbb\xbf")) raw[3..] else raw;
    var doc = Document{ .body = source };
    var lines = std.mem.splitScalar(u8, source, '\n');
    if (std.mem.eql(u8, std.mem.trimEnd(u8, lines.first(), " \r\t"), "---")) {
        var closed = false;
        while (lines.next()) |line| {
            if (std.mem.eql(u8, std.mem.trimEnd(u8, line, " \r\t"), "---")) {
                doc.body = lines.rest();
                closed = true;
                break;
            }
            if (line.len == 0 or std.ascii.isWhitespace(line[0])) continue;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const key = scalar(line[0..colon]);
            const raw_value = line[colon + 1 ..];
            const v = scalar(raw_value);
            if (std.mem.eql(u8, key, "disable-model-invocation")) {
                // A duplicate or unsupported value cannot override a true
                // restriction and accidentally advertise a manual skill.
                doc.manual_only = doc.manual_only or !std.ascii.eqlIgnoreCase(v, "false");
            }
            if (v.len == 0) continue;
            if (std.mem.eql(u8, key, "name")) doc.name = v;
            if (std.mem.eql(u8, key, "description")) {
                const spec = withoutComment(raw_value);
                doc.description_quoted = spec[0] == '\'' or spec[0] == '"';
                if (spec.len <= 2 and (spec[0] == '|' or spec[0] == '>') and (spec.len == 1 or spec[1] == '-' or spec[1] == '+')) {
                    const block = lines.rest();
                    while (true) {
                        var trial = lines;
                        const next = trial.next() orelse break;
                        if (next.len != 0 and !std.ascii.isWhitespace(next[0])) break;
                        lines = trial;
                    }
                    doc.description = block[0 .. block.len - lines.rest().len];
                    doc.style = if (spec[0] == '>') .folded else .literal;
                } else {
                    doc.description = v;
                    doc.style = .plain;
                }
                doc.has_description = std.mem.trim(u8, doc.description, " \t\r\n").len != 0;
            }
            if (std.mem.eql(u8, key, "argument-hint")) {
                doc.argument_hint = v;
                // Retain the winning scalar's original quoting without
                // changing its legacy value or parsing additional YAML.
                const original = std.mem.trimStart(u8, raw_value, " \r\t");
                doc.argument_hint_quoted = original[0] == '\'' or original[0] == '"';
            }
        }
        if (!closed) doc = .{ .body = source, .manual_only = true };
    }
    if (!doc.has_description) {
        doc.style = .plain;
        if (firstBodyDescription(doc.body)) |summary| doc.description = summary;
    }
    return doc;
}

/// A strictly framed CR-only prompt gets an arena-backed document view.
pub fn parsePrompt(arena: std.mem.Allocator, raw: []const u8) !Document {
    if (raw.len > 512 * 1024) return parse(raw);
    const source = if (std.mem.startsWith(u8, raw, "\xef\xbb\xbf")) raw[3..] else raw;
    if (!std.mem.startsWith(u8, source, "---\r") or std.mem.indexOfScalar(u8, source, '\n') != null)
        return parse(raw);

    const fence = "\r---";
    const closing = std.mem.indexOf(u8, source[3..], fence) orelse return parse(raw);
    const after_closing = 3 + closing + fence.len;
    if (after_closing < source.len and source[after_closing] != '\r') return parse(raw);

    const normalized = try arena.dupe(u8, source);
    for (normalized) |*byte| {
        if (byte.* == '\r') byte.* = '\n';
    }
    var doc = parse(normalized);
    doc.body = @import("../agent/command_space.zig").trim(doc.body);
    if (!doc.has_description) doc.description = firstBodyDescription(doc.body) orelse "";
    return doc;
}

test "front matter handles BOM and CRLF without evaluating syntax" {
    const d = parse("\xef\xbb\xbf---\r\nname: hi\r\ndescription: 'hello'\r\ndisable-model-invocation: true\r\n---\r\nbody\r\n");
    try std.testing.expectEqualStrings("hi", d.name.?);
    try std.testing.expectEqualStrings("hello", d.description);
    try std.testing.expect(d.manual_only);
    try std.testing.expectEqualStrings("body\r\n", d.body);
}

test "folded and literal descriptions stay in the header and manual restrictions fail closed" {
    const a = std.testing.allocator;
    const doc = parse("---\r\nname: chosen # note\r\ndescription: >- # summary\r\n  one\r\n  two\r\n\r\n  next\r\n  with # hash\r\nargument-hint: '[args #1]' # comment\r\ndisable-model-invocation: TRUE # private\r\ndisable-model-invocation: false\r\n---\r\nbody");
    const summary = try doc.describe(a, 1024);
    defer a.free(summary);
    try std.testing.expectEqualStrings("one two\nnext with # hash", summary);
    try std.testing.expect(doc.manual_only);
    try std.testing.expectEqualStrings("[args #1]", doc.argument_hint.?);
    try std.testing.expectEqualStrings("chosen", doc.name.?);
    try std.testing.expectEqualStrings("body", doc.body);
    const literal = parse("---\ndescription: |\n  heading\n    nested\n  tail\n---\nbody");
    const block = try literal.describe(a, 100);
    defer a.free(block);
    try std.testing.expectEqualStrings("heading\n  nested\ntail", block);
    const cut = try parse("---\ndescription: 'héllo #1' # comment\n---\nbody").describe(a, 2);
    defer a.free(cut);
    try std.testing.expectEqualStrings("h", cut);
    try std.testing.expect(parse("---\ndisable-model-invocation: &alias\n---\ntext").manual_only);
    try std.testing.expect(!parse("---\ndescription: useful\ndisable-model-invocation: false # public\n---\ntext").manual_only);
    try std.testing.expect(!parse("body without fields").has_description);
}

test "Markdown body descriptions preserve literal hashes and only strip ATX heading markers" {
    const t = std.testing;
    const cases = [_]struct { source: []const u8, summary: []const u8 }{
        .{ .source = "Notes for C#\nIgnored second line", .summary = "Notes for C#" },
        .{ .source = "#literal\nOther", .summary = "#literal" },
        .{ .source = "Ordinary tail ###", .summary = "Ordinary tail ###" },
        .{ .source = "   ##\tNotes for C# ### \r\nOther", .summary = "Notes for C#" },
        .{ .source = "# Heading C#\n", .summary = "Heading C#" },
        .{ .source = "# #literal\n", .summary = "#literal" },
        .{ .source = "####### not a heading #", .summary = "####### not a heading #" },
        .{ .source = "    # indented #", .summary = "# indented #" },
        .{ .source = "## escaped closing \\###", .summary = "escaped closing \\###" },
        .{ .source = "\n \t # # \r\n#######\n\nNotes for C#\n", .summary = "Notes for C#" },
        .{ .source = "\n#\n ## \n", .summary = "" },
    };
    for (cases) |example| {
        const doc = parse(example.source);
        try t.expect(!doc.has_description);
        try t.expectEqualStrings(example.summary, doc.description);
        try t.expectEqualStrings(example.source, doc.body);
    }

    const body = "## Body #\n";
    const explicit = parse("---\ndescription: '#literal C#'\ndisable-model-invocation: true\n---\n" ++ body);
    try t.expect(explicit.has_description);
    try t.expect(explicit.manual_only);
    try t.expectEqualStrings("#literal C#", explicit.description);
    try t.expectEqualStrings(body, explicit.body);
}

test "prompt body descriptions skip ECMAScript-whitespace-only lines" {
    const t = std.testing;
    const cases = [_]struct { source: []const u8, summary: []const u8 }{
        .{ .source = " \u{00a0}\u{2003}\t\u{3000}\r\nVisible project summary\nOther text", .summary = "Visible project summary" },
        .{ .source = "\u{00a0}\n\u{3000}\n", .summary = "" },
        .{ .source = "\u{00a0}Visible margin\nOther text", .summary = "\u{00a0}Visible margin" },
        .{ .source = "\u{200b}\nOther text", .summary = "\u{200b}" },
        .{ .source = "\u{0085}\nOther text", .summary = "\u{0085}" },
    };
    for (cases) |example| {
        const doc = parse(example.source);
        try t.expect(!doc.has_description);
        try t.expectEqualStrings(example.summary, doc.description);
        try t.expectEqualStrings(example.source, doc.body);
    }

    const body = "\u{00a0}\nThe body stays literal\n";
    const explicit = parse("---\ndescription: '\u{00a0}'\ndisable-model-invocation: true\n---\n" ++ body);
    try t.expect(explicit.has_description);
    try t.expect(explicit.manual_only);
    try t.expectEqualStrings("\u{00a0}", explicit.description);
    try t.expectEqualStrings(body, explicit.body);
}
