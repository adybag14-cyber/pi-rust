//! Non-executable Markdown front matter for native prompt and skill resources.
//! Single-line scalar fields only; never evaluate YAML tags or expressions.
const std = @import("std");

pub const Document = struct {
    body: []const u8,
    name: ?[]const u8 = null,
    description: []const u8 = "",
    argument_hint: ?[]const u8 = null,
    manual_only: bool = false,
};

fn scalar(s: []const u8) []const u8 {
    const clean = std.mem.trim(u8, s, " \t\r");
    if (clean.len >= 2 and (clean[0] == '"' or clean[0] == '\'') and clean[clean.len - 1] == clean[0]) return clean[1 .. clean.len - 1];
    return clean;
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
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const key = line[0..colon];
            const v = scalar(line[colon + 1 ..]);
            if (v.len == 0) continue;
            if (std.mem.eql(u8, key, "name")) doc.name = v;
            if (std.mem.eql(u8, key, "description")) doc.description = v;
            if (std.mem.eql(u8, key, "argument-hint")) doc.argument_hint = v;
            if (std.mem.eql(u8, key, "disable-model-invocation")) doc.manual_only = std.ascii.eqlIgnoreCase(v, "true");
        }
        if (!closed) doc = .{ .body = source };
    }
    if (doc.description.len == 0) {
        var body = std.mem.splitScalar(u8, doc.body, '\n');
        while (body.next()) |line| {
            const summary = std.mem.trim(u8, line, " \r\t#");
            if (summary.len == 0) continue;
            doc.description = summary;
            break;
        }
    }
    return doc;
}

test "front matter handles BOM and CRLF without evaluating syntax" {
    const d = parse("\xef\xbb\xbf---\r\nname: hi\r\ndescription: 'hello'\r\ndisable-model-invocation: true\r\n---\r\nbody\r\n");
    try std.testing.expectEqualStrings("hi", d.name.?);
    try std.testing.expectEqualStrings("hello", d.description);
    try std.testing.expect(d.manual_only);
    try std.testing.expectEqualStrings("body\r\n", d.body);
}
