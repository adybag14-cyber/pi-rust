//! Optional text projection for complete, bounded Mermaid flowchart fences.
//! No Mermaid runtime, external process, HTML, link, image or directive is
//! executed. Unrecognized input stays in the original Markdown code block.
const std = @import("std");
const Writer = std.Io.Writer;
const max_source = 8192;
const max_nodes = 32;
const max_edges = 64;
const Direction = enum { horizontal, vertical };
const Node = struct { id: []const u8, label: ?[]const u8 = null };
const Edge = struct { from: usize, to: usize };
const Fence = struct { mark: u8, width: usize };

fn eq(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, left, right);
}

fn safeLabel(text: []const u8) bool {
    if (text.len == 0 or text.len > 56 or std.mem.indexOfAny(u8, text, "<>[]") != null) return false;
    const view = std.unicode.Utf8View.init(text) catch return false;
    var chars = view.iterator();
    while (chars.nextCodepoint()) |c| {
        if (c < 32 or (c >= 127 and c <= 159) or c == 0x2028 or c == 0x2029 or
            (c >= 0x202a and c <= 0x202e) or (c >= 0x2066 and c <= 0x2069)) return false;
    }
    return true;
}

fn node(input: []const u8) ?Node {
    const text = std.mem.trim(u8, input, " \t\r");
    if (text.len == 0 or !std.ascii.isAlphabetic(text[0])) return null;
    var i: usize = 1;
    while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '_')) i += 1;
    if (i > 24) return null;
    const tail = std.mem.trim(u8, text[i..], " \t");
    if (tail.len == 0) return .{ .id = text[0..i] };
    if (tail.len < 3 or tail[0] != '[' or tail[tail.len - 1] != ']') return null;
    const label = std.mem.trim(u8, tail[1 .. tail.len - 1], " \t");
    if (!safeLabel(label)) return null;
    return .{ .id = text[0..i], .label = label };
}

pub const Diagram = struct {
    direction: Direction,
    nodes: [max_nodes]Node = undefined,
    edges: [max_edges]Edge = undefined,
    node_count: usize = 0,
    edge_count: usize = 0,

    fn put(self: *Diagram, item: Node) ?usize {
        for (self.nodes[0..self.node_count], 0..) |*current, n| {
            if (!eq(item.id, current.id)) continue;
            if (item.label) |proposed| {
                if (current.label) |previous| {
                    if (!eq(previous, proposed)) return null;
                } else current.label = proposed;
            }
            return n;
        }
        if (self.node_count == self.nodes.len) return null;
        self.nodes[self.node_count] = item;
        self.node_count += 1;
        return self.node_count - 1;
    }

    fn label(self: *const Diagram, index: usize) []const u8 {
        const selected = self.nodes[index];
        return selected.label orelse selected.id;
    }

    pub fn draw(self: *const Diagram, out: *Writer, padded: bool) !void {
        const pad: []const u8 = if (padded) " " else "";
        for (self.edges[0..self.edge_count], 0..) |edge, i| {
            const left = self.label(edge.from);
            const right = self.label(edge.to);
            if (self.direction == .horizontal) {
                try out.print("{s}[{s}] --> [{s}]{s}\n", .{ pad, left, right, pad });
            } else {
                if (i != 0) try out.print("{s}{s}\n", .{ pad, pad });
                try out.print("{s}[{s}]{s}\n{s}  |{s}\n{s}  v{s}\n{s}[{s}]{s}\n", .{
                    pad, left, pad, pad, pad, pad, pad, pad, right, pad,
                });
            }
        }
    }
};

fn parse(body: []const u8) ?Diagram {
    if (body.len == 0 or body.len > max_source) return null;
    var lines = std.mem.splitScalar(u8, body, '\n');
    var direction: ?Direction = null;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const kind = words.next() orelse return null;
        if (!eq(kind, "flowchart") and !eq(kind, "graph")) return null;
        const value = words.next() orelse return null;
        if (words.next() != null) return null;
        direction = if (eq(value, "LR"))
            .horizontal
        else if (eq(value, "TD") or eq(value, "TB"))
            .vertical
        else
            return null;
        break;
    }
    var diagram = Diagram{ .direction = direction orelse return null };
    while (lines.next()) |raw| {
        var line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (line[line.len - 1] == ';') line = std.mem.trimEnd(u8, line[0 .. line.len - 1], " \t");
        if (std.mem.indexOf(u8, line, "-->")) |at| {
            if (diagram.edge_count == diagram.edges.len) return null;
            const from = diagram.put(node(line[0..at]) orelse return null) orelse return null;
            const to = diagram.put(node(line[at + 3 ..]) orelse return null) orelse return null;
            diagram.edges[diagram.edge_count] = .{ .from = from, .to = to };
            diagram.edge_count += 1;
        } else {
            _ = diagram.put(node(line) orelse return null) orelse return null;
        }
    }
    if (diagram.edge_count == 0) return null;
    var connected: [max_nodes]bool = @splat(false);
    for (diagram.edges[0..diagram.edge_count]) |edge| {
        connected[edge.from] = true;
        connected[edge.to] = true;
    }
    for (connected[0..diagram.node_count]) |used| if (!used) return null;
    return diagram;
}

fn marker(text: []const u8) ?Fence {
    if (text.len == 0 or (text[0] != 0x60 and text[0] != '~')) return null;
    var length: usize = 1;
    while (length < text.len and text[length] == text[0]) length += 1;
    if (length < 3) return null;
    return .{ .mark = text[0], .width = length };
}

/// Do not advance the real iterator until the whole supported block matches.
pub fn readBlock(opening: []const u8, text: []const u8, remainder: *std.mem.SplitIterator(u8, .scalar)) ?Diagram {
    const lead = std.mem.trim(u8, opening, " \t\r");
    const fence = marker(lead) orelse return null;
    if (!eq(std.mem.trim(u8, lead[fence.width..], " \t"), "mermaid")) return null;
    var cursor = remainder.*;
    const first = cursor.index orelse return null;
    while (cursor.index) |offset| {
        const raw = cursor.next() orelse break;
        if (offset - first > max_source or raw.len > max_source) break;
        const line = std.mem.trim(u8, raw, " \t\r");
        const tail = marker(line) orelse continue;
        if (tail.mark != fence.mark or tail.width < fence.width or line[tail.width..].len != 0) continue;
        const diagram = parse(text[first..offset]) orelse return null;
        remainder.* = cursor;
        return diagram;
    }
    return null;
}

/// An optional terminal presentation filter. Stream prose immediately, keep
/// other fenced code literal, and retain only one bounded possible diagram.
pub const Stream = struct {
    const max_lead = 96;
    const State = enum { lead, prose, literal, diagram, passthrough };

    const Closing = struct {
        phase: enum { indent, marks, tail, rejected } = .indent,
        width: usize = 0,

        fn feed(self: *Closing, fence: Fence, fragment: []const u8) void {
            for (fragment) |c| {
                const whitespace = c == ' ' or c == '\t' or c == '\r';
                switch (self.phase) {
                    .indent => {
                        if (whitespace) continue;
                        if (c != fence.mark) {
                            self.phase = .rejected;
                            return;
                        }
                        self.phase = .marks;
                        self.width = 1;
                    },
                    .marks => {
                        if (c == fence.mark) {
                            if (self.width < fence.width) self.width += 1;
                        } else if (whitespace) {
                            self.phase = .tail;
                        } else {
                            self.phase = .rejected;
                            return;
                        }
                    },
                    .tail => if (!whitespace) {
                        self.phase = .rejected;
                        return;
                    },
                    .rejected => return,
                }
            }
        }

        fn matches(self: Closing, fence: Fence) bool {
            return self.width == fence.width and (self.phase == .marks or self.phase == .tail);
        }
    };

    state: State = .lead,
    lead: [max_lead]u8 = undefined,
    lead_len: usize = 0,
    leading_marker: u8 = 0,
    leading_width: usize = 0,
    lead_info: bool = false,
    fence: Fence = undefined,
    closing: Closing = .{},
    body: [max_source + 2 * (max_lead + 1)]u8 = undefined,
    body_len: usize = 0,

    fn beginLine(self: *Stream) void {
        self.state = .lead;
        self.lead_len = 0;
        self.leading_marker = 0;
        self.leading_width = 0;
        self.lead_info = false;
    }

    fn couldOpen(self: *Stream, c: u8) bool {
        if (self.lead_info) return true;
        if (self.leading_marker == 0) {
            if (c == ' ' or c == '\t' or c == '\r') return true;
            if (c != 0x60 and c != '~') return false;
            self.leading_marker = c;
            self.leading_width = 1;
        } else if (c == self.leading_marker) {
            self.leading_width += 1;
        } else {
            if (self.leading_width < 3) return false;
            self.lead_info = true;
        }
        return true;
    }

    fn endLead(self: *Stream, out: *Writer) !void {
        const original = self.lead[0..self.lead_len];
        const line = std.mem.trim(u8, original, " \t\r");
        if (marker(line)) |fence| {
            self.fence = fence;
            self.closing = .{};
            if (eq(std.mem.trim(u8, line[fence.width..], " \t"), "mermaid")) {
                @memcpy(self.body[0..original.len], original);
                self.body[original.len] = '\n';
                self.body_len = original.len + 1;
                self.state = .diagram;
                return;
            }
            self.state = .literal;
        } else {
            self.beginLine();
        }
        try out.writeAll(original);
        try out.writeByte('\n');
    }

    fn endDiagram(self: *Stream, out: *Writer, padded: bool) !void {
        const raw = self.body[0..self.body_len];
        var lines = std.mem.splitScalar(u8, raw, '\n');
        const opener = lines.next().?;
        if (readBlock(opener, raw, &lines)) |diagram| {
            try diagram.draw(out, padded);
        } else {
            try out.writeAll(raw);
        }
        self.body_len = 0;
        self.beginLine();
    }

    pub fn push(self: *Stream, out: *Writer, text: []const u8, padded: bool) Writer.Error!void {
        var rest = text;
        while (rest.len != 0) {
            switch (self.state) {
                .lead => {
                    const c = rest[0];
                    if (c == '\n') {
                        try self.endLead(out);
                    } else if (!self.couldOpen(c)) {
                        try out.writeAll(self.lead[0..self.lead_len]);
                        self.state = .prose;
                        continue;
                    } else if (self.lead_len == self.lead.len) {
                        // An unbounded ambiguous opener may be someone else's
                        // code fence. Do not guess or buffer it.
                        try out.writeAll(self.lead[0..self.lead_len]);
                        self.state = .passthrough;
                        continue;
                    } else {
                        self.lead[self.lead_len] = c;
                        self.lead_len += 1;
                    }
                    rest = rest[1..];
                },
                .prose, .literal, .diagram => {
                    const newline = std.mem.indexOfScalar(u8, rest, '\n');
                    const part = rest[0..if (newline) |i| i + 1 else rest.len];
                    if (self.state == .diagram and part.len > self.body.len - self.body_len) {
                        try out.writeAll(self.body[0..self.body_len]);
                        self.body_len = 0;
                        self.state = .literal;
                        continue;
                    }
                    if (self.state != .prose) {
                        self.closing.feed(self.fence, if (newline) |i| part[0..i] else part);
                    }
                    if (self.state == .diagram) {
                        @memcpy(self.body[self.body_len..][0..part.len], part);
                        self.body_len += part.len;
                        if (newline != null and self.closing.matches(self.fence)) try self.endDiagram(out, padded);
                    } else {
                        try out.writeAll(part);
                        if (newline != null and (self.state == .prose or self.closing.matches(self.fence))) self.beginLine();
                    }
                    if (newline != null) self.closing = .{};
                    rest = rest[part.len..];
                },
                .passthrough => return out.writeAll(rest),
            }
        }
    }

    /// A cancelled/failed turn must never turn its final held fragment into
    /// a completed diagram. A successful turn may close its fence at EOF.
    pub fn finish(self: *Stream, out: *Writer, padded: bool, completed: bool) Writer.Error!void {
        switch (self.state) {
            .lead => try out.writeAll(self.lead[0..self.lead_len]),
            .diagram => if (completed and self.closing.matches(self.fence)) {
                try self.endDiagram(out, padded);
            } else {
                try out.writeAll(self.body[0..self.body_len]);
            },
            else => {},
        }
        self.body_len = 0;
        self.closing = .{};
        self.beginLine();
    }
};

test "streaming Mermaid holds only candidate fences and survives every chunk split" {
    const t = std.testing;
    const raw = "prose before\n~~~mermaid\r\nflowchart LR\r\nA[R\u{e9}sum\u{e9}] --> B[Done]\r\n~~~~\r\nafter";
    const projected = "prose before\n[R\u{e9}sum\u{e9}] --> [Done]\nafter";
    for (0..raw.len + 1) |at| {
        var stream: Stream = .{};
        var out: Writer.Allocating = .init(t.allocator);
        defer out.deinit();
        try stream.push(&out.writer, raw[0..at], false);
        try stream.push(&out.writer, raw[at..], false);
        try stream.finish(&out.writer, false, true);
        try t.expectEqualStrings(projected, out.written());
    }

    var stream: Stream = .{};
    var out: Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try stream.push(&out.writer, "prose before\n~~", false);
    try t.expectEqualStrings("prose before\n", out.written());
    try stream.push(&out.writer, "~mermaid\nflowchart LR\nA --> B\n~~", false);
    try t.expectEqualStrings("prose before\n", out.written());
    try stream.push(&out.writer, "~\nafter", false);
    try t.expectEqualStrings("prose before\n[A] --> [B]\nafter", out.written());
}

test "streaming Mermaid keeps unsupported nested unfinished and over-limit source exact" {
    const t = std.testing;
    const supported = "~~~mermaid\nflowchart LR\nA --> B\n~~~";
    const inputs = [_][]const u8{
        "~~~mermaid\nsequenceDiagram\nA --> B\n~~~\nend",
        "\x60\x60\x60text\n" ++ supported ++ "\n\x60\x60\x60\nend",
        "~~~mermaid\nflowchart LR\nA --> B\n~~\n",
        "~~~mermaid\nflowchart LR\nA --> B\n~~~~ unexpected\n",
        (" " ** (Stream.max_lead + 1)) ++ "~~~code\n" ++ supported ++ "\n~~~\nend",
        "~~~mermaid\nflowchart LR\n" ++ (" " ** (max_source + 200)) ++ "\nA --> B\n~~~\nend",
    };
    for (inputs) |raw| {
        var stream: Stream = .{};
        var out: Writer.Allocating = .init(t.allocator);
        defer out.deinit();
        for (0..raw.len) |i| try stream.push(&out.writer, raw[i..][0..1], false);
        try stream.finish(&out.writer, false, true);
        try t.expectEqualStrings(raw, out.written());
    }

    var stream: Stream = .{};
    var out: Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try stream.push(&out.writer, supported, true);
    try t.expectEqualStrings("", out.written());
    try stream.finish(&out.writer, true, false);
    try t.expectEqualStrings(supported, out.written());
    try stream.push(&out.writer, "\n" ++ supported, true);
    try stream.finish(&out.writer, true, true);
    try t.expectEqualStrings(supported ++ "\n [A] --> [B] \n", out.written());
}

test "bounded Mermaid text layout supports labelled native flowchart edges only" {
    const t = std.testing;
    const left = parse("flowchart LR\nnew[Start] --> check[Review π];\ncheck --> finish\nfinish[Done]") orelse return error.NoDiagram;
    var bytes: [256]u8 = undefined;
    var out = Writer.fixed(&bytes);
    try left.draw(&out, false);
    try t.expectEqualStrings("[Start] --> [Review π]\n[Review π] --> [Done]\n", out.buffered());
    const down = parse("graph TD\nA --> B") orelse return error.NoDiagram;
    out = Writer.fixed(&bytes);
    try down.draw(&out, true);
    try t.expectEqualStrings(" [A] \n   | \n   v \n [B] \n", out.buffered());
    for ([_][]const u8{
        "sequenceDiagram\nA --> B",                       "flowchart RL\nA --> B",                      "flowchart LR\nA",                      "flowchart LR\nA --> B --> C", "flowchart LR\nA --> B\nC[Separate]",
        "flowchart LR\nA[X] --> B\nA[Y] --> C",           "flowchart LR\nA --> B\nclick A \"example\"", "flowchart LR\nA --> B[<b>unsafe</b>]", "flowchart LR\nA[\x1b] --> B", "flowchart LR\nA[\u{202e}x] --> B",
        "flowchart LR\nA --> B\n" ++ (" " ** max_source),
    }) |unsupported| try t.expect(parse(unsupported) == null);
}

test "diagram lookahead leaves unsupported and incomplete fences untouched" {
    const t = std.testing;
    const good = "~~~mermaid\r\nflowchart LR\r\nA --> B\r\n~~~~\r\nafter";
    var lines = std.mem.splitScalar(u8, good, '\n');
    try t.expect(readBlock(lines.next().?, good, &lines) != null);
    try t.expectEqualStrings("after", lines.next().?);
    const unknown = "~~~mermaid\nflowchart LR\nclick A 'file'\n~~~\nordinary";
    var fallback = std.mem.splitScalar(u8, unknown, '\n');
    try t.expect(readBlock(fallback.next().?, unknown, &fallback) == null);
    try t.expectEqualStrings("flowchart LR", fallback.next().?);
    const unfinished = "~~~mermaid\nflowchart LR\nA --> B\n\x60\x60\x60\n";
    var not_closed = std.mem.splitScalar(u8, unfinished, '\n');
    try t.expect(readBlock(not_closed.next().?, unfinished, &not_closed) == null);
    try t.expectEqualStrings("flowchart LR", not_closed.next().?);
}
