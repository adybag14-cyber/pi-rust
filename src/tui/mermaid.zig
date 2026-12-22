//! Optional text projection for complete, bounded Mermaid flowchart fences.
//! No Mermaid runtime, external process, HTML, link, image or directive is
//! executed. Unrecognized input stays in the original Markdown code block.
const std = @import("std");
const Writer = std.Io.Writer;
const max_source = 8192;
const max_nodes = 32;
const max_edges = 64;
const Direction = enum { horizontal, vertical, right_to_left, bottom_to_top };
const Shape = enum {
    square,
    rounded,
    decision,

    fn fromOpening(mark: u8) ?Shape {
        return switch (mark) {
            '[' => .square,
            '(' => .rounded,
            '{' => .decision,
            else => null,
        };
    }

    fn delimiters(self: Shape) [2]u8 {
        return switch (self) {
            .square => .{ '[', ']' },
            .rounded => .{ '(', ')' },
            .decision => .{ '{', '}' },
        };
    }
};
const Node = struct { id: []const u8, label: ?[]const u8 = null, shape: Shape = .square };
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
    if (tail.len < 3) return null;
    const shape = Shape.fromOpening(tail[0]) orelse return null;
    if (tail[tail.len - 1] != shape.delimiters()[1]) return null;
    const label = std.mem.trim(u8, tail[1 .. tail.len - 1], " \t");
    if (!safeLabel(label) or (shape != .square and std.mem.indexOfAny(u8, label, "(){}") != null)) return null;
    return .{ .id = text[0..i], .label = label, .shape = shape };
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
                    if (!eq(previous, proposed) or current.shape != item.shape) return null;
                } else {
                    current.label = proposed;
                    current.shape = item.shape;
                }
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
            const from_marks = self.nodes[edge.from].shape.delimiters();
            const to_marks = self.nodes[edge.to].shape.delimiters();
            if (self.direction == .horizontal) {
                try out.print("{s}{c}{s}{c} --> {c}{s}{c}{s}\n", .{ pad, from_marks[0], left, from_marks[1], to_marks[0], right, to_marks[1], pad });
            } else if (self.direction == .right_to_left) {
                try out.print("{s}{c}{s}{c} <-- {c}{s}{c}{s}\n", .{ pad, to_marks[0], right, to_marks[1], from_marks[0], left, from_marks[1], pad });
            } else if (self.direction == .bottom_to_top) {
                if (i != 0) try out.print("{s}{s}\n", .{ pad, pad });
                // The destination is above the source; the edge itself stays directed from source to destination.
                try out.print("{s}{c}{s}{c}{s}\n{s}  ^{s}\n", .{ pad, to_marks[0], right, to_marks[1], pad, pad, pad });
                try out.print("{s}  |{s}\n{s}{c}{s}{c}{s}\n", .{ pad, pad, pad, from_marks[0], left, from_marks[1], pad });
            } else {
                if (i != 0) try out.print("{s}{s}\n", .{ pad, pad });
                try out.print("{s}{c}{s}{c}{s}\n{s}  |{s}\n{s}  v{s}\n{s}{c}{s}{c}{s}\n", .{
                    pad,         from_marks[0], left,        from_marks[1], pad,
                    pad,         pad,           pad,         pad,           pad,
                    to_marks[0], right,         to_marks[1], pad,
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
        else if (eq(value, "RL"))
            .right_to_left
        else if (eq(value, "TD") or eq(value, "TB"))
            .vertical
        else if (eq(kind, "flowchart") and eq(value, "BT"))
            .bottom_to_top
        else
            return null;
        break;
    }
    var diagram = Diagram{ .direction = direction orelse return null };
    while (lines.next()) |raw| {
        var line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "%%")) {
            // Ordinary comments need a visible separator, never a directive
            // or another marker. Only the physical CR of CRLF may be ignored.
            const physical = if (lines.index != null and std.mem.endsWith(u8, raw, "\r")) raw[0 .. raw.len - 1] else raw;
            const comment = std.mem.trimStart(u8, physical, " ");
            if (!std.mem.startsWith(u8, comment, "%% ")) return null;
            const note = std.mem.trim(u8, comment[3..], " ");
            if (note.len == 0 or note[0] == '{' or note[0] == '}' or note[0] == '%') return null;
            var previous_percent = false;
            for (note) |byte| {
                if (!std.ascii.isPrint(byte) or (previous_percent and byte == '%')) return null;
                previous_percent = byte == '%';
            }
            continue;
        }
        if (line[line.len - 1] == ';') line = std.mem.trimEnd(u8, line[0 .. line.len - 1], " \t");
        if (!putBodyLine(&diagram, line)) return null;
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

fn putBodyLine(diagram: *Diagram, line: []const u8) bool {
    var start: usize = 0;
    var closing: u8 = 0;
    const has_interior_cr = std.mem.indexOfScalar(u8, line, '\r') != null;
    for (line, 0..) |byte, at| {
        if (closing != 0) {
            if (byte == closing) {
                closing = 0;
            } else if (byte == '[' or byte == ']' or
                (closing != ']' and std.mem.indexOfScalar(u8, "(){}", byte) != null))
            {
                return false;
            }
            continue;
        }
        if (Shape.fromOpening(byte)) |shape| {
            if (shape != .square and has_interior_cr) return false;
            closing = shape.delimiters()[1];
            continue;
        }
        switch (byte) {
            ']', ')', '}' => return false,
            ';' => {
                // New separators may not reinterpret a carriage return.
                if (has_interior_cr or !putStatement(diagram, line[start..at], false)) return false;
                start = at + 1;
            },
            else => {},
        }
    }
    return closing == 0 and putStatement(diagram, line[start..], has_interior_cr);
}

fn putStatement(diagram: *Diagram, line: []const u8, has_interior_cr: bool) bool {
    if (std.mem.indexOf(u8, line, "-->")) |at| {
        if (diagram.edge_count == diagram.edges.len) return false;
        var from = diagram.put(node(line[0..at]) orelse return false) orelse return false;
        var remaining = line[at + 3 ..];
        while (true) {
            // Admitted labels cannot contain '>', so a new arrow can
            // only end an operand. Keep legacy CR trimming single-edge only.
            const next = std.mem.indexOf(u8, remaining, "-->");
            if (next != null and has_interior_cr) return false;
            const end = next orelse remaining.len;
            const to = diagram.put(node(remaining[0..end]) orelse return false) orelse return false;
            diagram.edges[diagram.edge_count] = .{ .from = from, .to = to };
            diagram.edge_count += 1;
            const split = next orelse break;
            if (diagram.edge_count == diagram.edges.len) return false;
            from = to;
            remaining = remaining[split + 3 ..];
        }
    } else {
        _ = diagram.put(node(line) orelse return false) orelse return false;
    }
    return true;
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

test "bounded Mermaid skips only distinct ordinary full-line comments and preserves fallback bytes" {
    const t = std.testing;
    const comment_wire = "~~~mermaid\r\nflowchart LR\r\n  %% ordinary note 100%\r\nA[Start] --> B[Done]\r\n%% additional note\r\n~~~\r\nafter";
    var comment_lines = std.mem.splitScalar(u8, comment_wire, '\n');
    const commented = readBlock(comment_lines.next().?, comment_wire, &comment_lines) orelse return error.NoDiagram;
    try t.expectEqual(@as(usize, 2), commented.node_count);
    try t.expectEqual(@as(usize, 1), commented.edge_count);
    var comment_storage: [128]u8 = undefined;
    var comment_writer = Writer.fixed(&comment_storage);
    try commented.draw(&comment_writer, false);
    try t.expectEqualStrings("[Start] --> [Done]\n", comment_writer.buffered());
    try t.expectEqualStrings("after", comment_lines.next().?);

    const comment_prefix = "flowchart LR\nA --> B\n";
    for ([_][]const u8{
        "%% before header\n" ++ comment_prefix,
        "flowchart LR\n%% comment without an edge",
        comment_prefix ++ "%%unseparated",
        comment_prefix ++ "%%   ",
        comment_prefix ++ "%%% ambiguous",
        comment_prefix ++ "%% % ambiguous",
        comment_prefix ++ "%% {init: {}}",
        comment_prefix ++ "%% }",
        comment_prefix ++ "%% ordinary %% another marker",
        comment_prefix ++ "%%\tseparated by control",
        comment_prefix ++ "\t%% prefixed by control",
        comment_prefix ++ "%% embedded\x1bcontrol",
        comment_prefix ++ "%% non-ASCII \u{e9}",
        comment_prefix ++ "%% lone carriage return\r",
        comment_prefix ++ "%% double carriage return\r\r\n",
    }) |comment_refused| try t.expect(parse(comment_refused) == null);

    // Pre-admitted literal percent characters in a node label are not comments.
    const percent_label = parse("flowchart LR\nA[Keep %% literal] --> B") orelse return error.NoDiagram;
    try t.expectEqualStrings("Keep %% literal", percent_label.label(percent_label.edges[0].from));
    const comment_cap_prefix = comment_prefix ++ "%% ";
    const comment_at_cap = comment_cap_prefix ++ ("x" ** (max_source - comment_cap_prefix.len));
    try t.expect(parse(comment_at_cap) != null);
    try t.expect(parse(comment_at_cap ++ "x") == null);

    const comment_directive = "~~~mermaid\nflowchart LR\nA --> B\n%%{init: {}}%%\n~~~\nafter";
    const comment_inline = "~~~mermaid\nflowchart LR\nA --> B %% inline note\n~~~\nafter";
    for ([_][]const u8{ comment_directive, comment_inline }) |comment_raw| {
        var comment_fallback = std.mem.splitScalar(u8, comment_raw, '\n');
        try t.expect(readBlock(comment_fallback.next().?, comment_raw, &comment_fallback) == null);
        try t.expectEqualStrings("flowchart LR", comment_fallback.next().?);
    }

    const comment_cases = [_]struct { raw: []const u8, expected: []const u8 }{
        .{ .raw = comment_wire, .expected = "[Start] --> [Done]\nafter" },
        .{ .raw = comment_directive, .expected = comment_directive },
        .{ .raw = comment_inline, .expected = comment_inline },
    };
    for (comment_cases) |comment_case| {
        for (0..comment_case.raw.len + 1) |comment_split| {
            var comment_stream: Stream = .{};
            var comment_output: Writer.Allocating = .init(t.allocator);
            defer comment_output.deinit();
            try comment_stream.push(&comment_output.writer, comment_case.raw[0..comment_split], false);
            try comment_stream.push(&comment_output.writer, comment_case.raw[comment_split..], false);
            try comment_stream.finish(&comment_output.writer, false, true);
            try t.expectEqualStrings(comment_case.expected, comment_output.written());
        }
    }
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
        "sequenceDiagram\nA --> B",                       "flowchart ZZ\nA --> B",                      "flowchart LR\nA",                      "flowchart LR\nA --> B --> 0", "flowchart LR\nA --> B\nC[Separate]",
        "flowchart LR\nA[X] --> B\nA[Y] --> C",           "flowchart LR\nA --> B\nclick A \"example\"", "flowchart LR\nA --> B[<b>unsafe</b>]", "flowchart LR\nA[\x1b] --> B", "flowchart LR\nA[\u{202e}x] --> B",
        "flowchart LR\nA --> B\n" ++ (" " ** max_source),
    }) |unsupported| try t.expect(parse(unsupported) == null);
}

test "bounded Mermaid same-line chains keep adjacent edges and literal fallback" {
    const t = std.testing;
    const header = "~~~mermaid\r\nflowchart RL\r\n%% ordinary note A --> Z\r\n";
    const chain = "A[Start] --> B[Relay \u{03c0}] --> C[Finish];\r\n";
    const close = "~~~\r\nafter";
    const wire = header ++ chain ++ close;
    const plain = "[Relay \u{03c0}] <-- [Start]\n[Finish] <-- [Relay \u{03c0}]\n";
    const padded = " [Relay \u{03c0}] <-- [Start] \n [Finish] <-- [Relay \u{03c0}] \nafter";
    var lines = std.mem.splitScalar(u8, wire, '\n');
    const diagram = readBlock(lines.next().?, wire, &lines) orelse return error.NoDiagram;
    try t.expectEqualStrings("after", lines.next().?);
    try t.expectEqual(@as(usize, 3), diagram.node_count);
    try t.expectEqual(@as(usize, 2), diagram.edge_count);
    for ([_][]const u8{ "A", "B", "C" }, 0..) |id, i|
        try t.expectEqualStrings(id, diagram.nodes[i].id);
    try t.expectEqualDeep(Edge{ .from = 0, .to = 1 }, diagram.edges[0]);
    try t.expectEqualDeep(Edge{ .from = 1, .to = 2 }, diagram.edges[1]);

    var storage: [512]u8 = undefined;
    var out = Writer.fixed(&storage);
    try diagram.draw(&out, false);
    try t.expectEqualStrings(plain, out.buffered());

    const incomplete = header ++ chain ++ "~~\r\nafter";
    const missing = header ++ "A[Start] --> B -->\r\n" ++ close;
    const annotated = header ++ "A[Start] --> B -->|late annotation| C\r\n" ++ close;
    for ([_][]const u8{ incomplete, missing, annotated }) |literal| {
        var lookahead = std.mem.splitScalar(u8, literal, '\n');
        try t.expect(readBlock(lookahead.next().?, literal, &lookahead) == null);
        try t.expectEqualStrings("flowchart RL\r", lookahead.next().?);
    }
    for ([_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = wire, .expected = padded },
        .{ .input = incomplete, .expected = incomplete },
        .{ .input = missing, .expected = missing },
        .{ .input = annotated, .expected = annotated },
    }) |fixture| {
        for (0..fixture.input.len + 1) |split| {
            var stream: Stream = .{};
            out = Writer.fixed(&storage);
            try stream.push(&out, fixture.input[0..split], true);
            try stream.push(&out, fixture.input[split..], true);
            try stream.finish(&out, true, true);
            try t.expectEqualStrings(fixture.expected, out.buffered());
        }
    }

    const edge_limit = "flowchart LR\nA" ++ (" --> A" ** max_edges);
    const with_edge_limit = parse(edge_limit) orelse return error.NoDiagram;
    try t.expectEqual(@as(usize, max_edges), with_edge_limit.edge_count);
    try t.expect(parse(edge_limit ++ " --> A") == null);
    out = Writer.fixed(&storage);
    try out.writeAll("flowchart LR\nN0");
    for (1..max_nodes) |i| try out.print(" --> N{d}", .{i});
    const with_node_limit = parse(out.buffered()) orelse return error.NoDiagram;
    try t.expectEqual(@as(usize, max_nodes), with_node_limit.node_count);
    try out.writeAll(" --> Overflow");
    try t.expect(parse(out.buffered()) == null);
    try t.expect(parse("flowchart LR\nA[X] --> B --> A[Y]") == null);
    try t.expect(parse("flowchart LR\nA --> B\r --> C") == null);
    try t.expect(parse("graph BT\nA --> B --> C") == null);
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

test "bounded Mermaid RL reverses the display without changing edge identity" {
    const t = std.testing;
    const rtl = parse("flowchart RL\nA[Start] --> B[Finish]") orelse return error.NoDiagram;
    try t.expectEqual(@as(usize, 1), rtl.edge_count);
    const rtl_edge = rtl.edges[0];
    try t.expectEqualStrings("A", rtl.nodes[rtl_edge.from].id);
    try t.expectEqualStrings("B", rtl.nodes[rtl_edge.to].id);

    var rtl_storage: [128]u8 = undefined;
    var rtl_writer = Writer.fixed(&rtl_storage);
    try rtl.draw(&rtl_writer, false);
    try t.expectEqualStrings("[Finish] <-- [Start]\n", rtl_writer.buffered());
    rtl_writer = Writer.fixed(&rtl_storage);
    try rtl.draw(&rtl_writer, true);
    try t.expectEqualStrings(" [Finish] <-- [Start] \n", rtl_writer.buffered());

    try t.expect(parse("flowchart rl\nA --> B") == null);
    try t.expect(parse("flowchart RLL\nA --> B") == null);
}

test "bounded Mermaid flowchart BT draws upward without changing directed edges" {
    const t = std.testing;
    const wire = "~~~mermaid\r\nflowchart BT\r\nA[Lower landing] --> B[Relay π]\r\nB --> C[Upper landing]\r\n~~~\r\nafter";
    const plain = "[Relay π]\n  ^\n  |\n[Lower landing]\n\n[Upper landing]\n  ^\n  |\n[Relay π]\n";
    const padded = " [Relay π] \n   ^ \n   | \n [Lower landing] \n  \n [Upper landing] \n   ^ \n   | \n [Relay π] \n";
    var lines = std.mem.splitScalar(u8, wire, '\n');
    const diagram = readBlock(lines.next().?, wire, &lines) orelse return error.NoDiagram;
    try t.expectEqualStrings("after", lines.next().?);
    try t.expectEqual(@as(usize, 3), diagram.node_count);
    try t.expectEqual(@as(usize, 2), diagram.edge_count);
    for ([_][]const u8{ "A", "B", "C" }, 0..) |id, i| try t.expectEqualStrings(id, diagram.nodes[i].id);
    try t.expectEqualDeep(Edge{ .from = 0, .to = 1 }, diagram.edges[0]);
    try t.expectEqualDeep(Edge{ .from = 1, .to = 2 }, diagram.edges[1]);

    var storage: [256]u8 = undefined;
    var out = Writer.fixed(&storage);
    try diagram.draw(&out, false);
    try t.expectEqualStrings(plain, out.buffered());
    for (0..wire.len + 1) |split| {
        var stream: Stream = .{};
        out = Writer.fixed(&storage);
        try stream.push(&out, wire[0..split], true);
        try stream.push(&out, wire[split..], true);
        try stream.finish(&out, true, true);
        try t.expectEqualStrings(padded ++ "after", out.buffered());
    }

    const unfinished = "~~~mermaid\nflowchart BT\nA --> B\n~~\nafter";
    var fallback = std.mem.splitScalar(u8, unfinished, '\n');
    try t.expect(readBlock(fallback.next().?, unfinished, &fallback) == null);
    try t.expectEqualStrings("flowchart BT", fallback.next().?);
    var held: Stream = .{};
    out = Writer.fixed(&storage);
    try held.push(&out, unfinished, true);
    try held.finish(&out, true, true);
    try t.expectEqualStrings(unfinished, out.buffered());
    try t.expect(parse("flowchart BT\nA --> B\n" ++ (" " ** max_source)) == null);
    try t.expect(parse("flowchart bt\nA --> B") == null);
    try t.expect(parse("graph BT\nA --> B") == null);
}

test "collected Mermaid RL advances only past a complete supported fence" {
    const t = std.testing;
    const rtl_complete = "~~~mermaid\r\ngraph RL\r\nA[Plan] --> B[Done]\r\n~~~~\r\nafter";
    var rtl_lines = std.mem.splitScalar(u8, rtl_complete, '\n');
    const rtl_block = readBlock(rtl_lines.next().?, rtl_complete, &rtl_lines) orelse return error.NoDiagram;
    var rtl_storage: [128]u8 = undefined;
    var rtl_writer = Writer.fixed(&rtl_storage);
    try rtl_block.draw(&rtl_writer, false);
    try t.expectEqualStrings("[Done] <-- [Plan]\n", rtl_writer.buffered());
    try t.expectEqualStrings("after", rtl_lines.next().?);

    const rtl_incomplete = "~~~mermaid\nflowchart RL\nA --> B\n~~\nafter";
    var rtl_fallback = std.mem.splitScalar(u8, rtl_incomplete, '\n');
    try t.expect(readBlock(rtl_fallback.next().?, rtl_incomplete, &rtl_fallback) == null);
    try t.expectEqualStrings("flowchart RL", rtl_fallback.next().?);
}

test "bounded Mermaid separates top-level same-line statements without splitting labels" {
    const t = std.testing;
    const header = "~~~mermaid\r\nflowchart LR\r\n%% fixture note; not a clause\r\n";
    const clauses = "A[Start; here] --> B[Relay]; B --> C[Finish] --> D[Done];\r\n";
    const close = "~~~\r\nafter";
    const complete = header ++ clauses ++ close;
    const projected = "[Start; here] --> [Relay]\n[Relay] --> [Finish]\n[Finish] --> [Done]\n";
    var lines = std.mem.splitScalar(u8, complete, '\n');
    const diagram = readBlock(lines.next().?, complete, &lines) orelse return error.NoDiagram;
    try t.expectEqualStrings("after", lines.next().?);
    try t.expectEqual(@as(usize, 4), diagram.node_count);
    try t.expectEqual(@as(usize, 3), diagram.edge_count);
    for ([_]Edge{ .{ .from = 0, .to = 1 }, .{ .from = 1, .to = 2 }, .{ .from = 2, .to = 3 } }, 0..) |edge, i|
        try t.expectEqualDeep(edge, diagram.edges[i]);
    try t.expectEqualStrings("Start; here", diagram.label(diagram.edges[0].from));
    var storage: [1024]u8 = undefined;
    var out = Writer.fixed(&storage);
    try diagram.draw(&out, false);
    try t.expectEqualStrings(projected, out.buffered());

    const empty_clause = header ++ "A --> B;; B --> C\r\n" ++ close;
    const annotated = header ++ "A --> B; B -->|annotation| C\r\n" ++ close;
    const inline_comment = header ++ "A --> B; %% not a full-line comment\r\n" ++ close;
    const interior_cr = header ++ "A --> B\r; B --> C\r\n" ++ close;
    const unfinished = header ++ clauses ++ "~~\r\nafter";
    for ([_][]const u8{ empty_clause, annotated, inline_comment, interior_cr, unfinished }) |literal| {
        var fallback = std.mem.splitScalar(u8, literal, '\n');
        try t.expect(readBlock(fallback.next().?, literal, &fallback) == null);
        try t.expectEqualStrings("flowchart LR\r", fallback.next().?);
    }
    for ([_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = complete, .expected = projected ++ "after" },
        .{ .input = empty_clause, .expected = empty_clause },
        .{ .input = annotated, .expected = annotated },
        .{ .input = inline_comment, .expected = inline_comment },
        .{ .input = interior_cr, .expected = interior_cr },
        .{ .input = unfinished, .expected = unfinished },
    }) |fixture| {
        for (0..fixture.input.len + 1) |cut| {
            var stream: Stream = .{};
            out = Writer.fixed(&storage);
            try stream.push(&out, fixture.input[0..cut], false);
            try stream.push(&out, fixture.input[cut..], false);
            try stream.finish(&out, false, true);
            try t.expectEqualStrings(fixture.expected, out.buffered());
        }
    }

    const edge_limit = "flowchart LR\n" ++ ("A --> B;" ** max_edges);
    const at_edge_limit = parse(edge_limit) orelse return error.NoDiagram;
    try t.expectEqual(@as(usize, max_edges), at_edge_limit.edge_count);
    try t.expect(parse(edge_limit ++ "A --> B;") == null);

    out = Writer.fixed(&storage);
    try out.writeAll("flowchart LR\n");
    for (1..max_nodes) |i| try out.print("N{d} --> N{d};", .{ i - 1, i });
    const at_node_limit = parse(out.buffered()) orelse return error.NoDiagram;
    try t.expectEqual(@as(usize, max_nodes), at_node_limit.node_count);
    try out.print("N{d} --> Overflow;", .{max_nodes - 1});
    try t.expect(parse(out.buffered()) == null);
}

test "bounded Mermaid draws rounded and decision nodes with literal fence fallback" {
    const t = std.testing;
    const header = "~~~mermaid\r\nflowchart LR\r\n";
    const body = "A --> B; A(Start; here); B{Review; now} --> C[Keep ({raw}); literal];\r\n";
    const close = "~~~\r\nafter";
    const complete = header ++ body ++ close;
    const expected = "(Start; here) --> {Review; now}\n{Review; now} --> [Keep ({raw}); literal]\n";
    var lines = std.mem.splitScalar(u8, complete, '\n');
    const diagram = readBlock(lines.next().?, complete, &lines) orelse return error.NoDiagram;
    try t.expectEqualStrings("after", lines.next().?);
    try t.expectEqual(@as(usize, 3), diagram.node_count);
    try t.expectEqual(@as(usize, 2), diagram.edge_count);
    for ([_]Edge{ .{ .from = 0, .to = 1 }, .{ .from = 1, .to = 2 } }, 0..) |edge, i|
        try t.expectEqualDeep(edge, diagram.edges[i]);
    try t.expectEqual(Shape.rounded, diagram.nodes[0].shape);
    try t.expectEqual(Shape.decision, diagram.nodes[1].shape);
    try t.expectEqual(Shape.square, diagram.nodes[2].shape);
    var storage: [512]u8 = undefined;
    var out = Writer.fixed(&storage);
    try diagram.draw(&out, false);
    try t.expectEqualStrings(expected, out.buffered());

    for ([_]struct { header_line: []const u8, padded: bool, output: []const u8 }{
        .{ .header_line = "flowchart RL\n", .padded = false, .output = "{Done} <-- (Send)\n" },
        .{ .header_line = "flowchart TD\n", .padded = false, .output = "(Send)\n  |\n  v\n{Done}\n" },
        .{ .header_line = "flowchart BT\n", .padded = true, .output = " {Done} \n   ^ \n   | \n (Send) \n" },
    }) |layout| {
        var wire: [64]u8 = undefined;
        const graph = try std.fmt.bufPrint(&wire, "{s}A(Send) --> B{{Done}}", .{layout.header_line});
        const projected = parse(graph) orelse return error.NoDiagram;
        out = Writer.fixed(&storage);
        try projected.draw(&out, layout.padded);
        try t.expectEqualStrings(layout.output, out.buffered());
    }

    const malformed = header ++ "A(Start) --> B{{Review}}\r\n" ++ close;
    const conflicting = header ++ "A(Start) --> B{Review}; A[Start]\r\n" ++ close;
    const unfinished = header ++ body ++ "~~\r\nafter";
    for ([_]struct { input_wire: []const u8, output: []const u8, supported: bool }{
        .{ .input_wire = complete, .output = expected ++ "after", .supported = true },
        .{ .input_wire = malformed, .output = malformed, .supported = false },
        .{ .input_wire = conflicting, .output = conflicting, .supported = false },
        .{ .input_wire = unfinished, .output = unfinished, .supported = false },
    }) |fixture| {
        if (!fixture.supported) {
            var fallback = std.mem.splitScalar(u8, fixture.input_wire, '\n');
            try t.expect(readBlock(fallback.next().?, fixture.input_wire, &fallback) == null);
            try t.expectEqualStrings("flowchart LR\r", fallback.next().?);
        }
        for (0..fixture.input_wire.len + 1) |cut| {
            var stream: Stream = .{};
            out = Writer.fixed(&storage);
            try stream.push(&out, fixture.input_wire[0..cut], false);
            try stream.push(&out, fixture.input_wire[cut..], false);
            try stream.finish(&out, false, true);
            try t.expectEqualStrings(fixture.output, out.buffered());
        }
    }
    for ([_][]const u8{
        "A((Start)) --> B{Review}",
        "A(Start} --> B{Review}",
        "A(Start) --> B{ }",
        "A(Start\x1b) --> B{Review}",
        "A(Start) -->|annotation| B{Review}",
        "A(Start)\r --> B{Review}",
        "A(Start) --> B{Review}; %% inline",
    }) |invalid| {
        var wire: [100]u8 = undefined;
        const graph = try std.fmt.bufPrint(&wire, "flowchart LR\n{s}", .{invalid});
        try t.expect(parse(graph) == null);
    }
    const label_at_cap = ("x" ** 56);
    try t.expect(parse("flowchart LR\nA(" ++ label_at_cap ++ ") --> B{Go}") != null);
    try t.expect(parse("flowchart LR\nA(" ++ label_at_cap ++ "x) --> B{Go}") == null);
    const source_prefix = "flowchart LR\nA(Start) --> B{Go}\n%% ";
    const source_at_cap = source_prefix ++ ("x" ** (max_source - source_prefix.len));
    try t.expect(parse(source_at_cap) != null);
    try t.expect(parse(source_at_cap ++ "x") == null);
}

test "streaming Mermaid RL is invariant across every chunk split" {
    const t = std.testing;
    const rtl_wire = "before\n~~~mermaid\r\nflowchart RL\r\nA[Start] --> B[R\u{e9}sum\u{e9}]\r\n~~~~\r\nafter";
    const rtl_presented = "before\n [R\u{e9}sum\u{e9}] <-- [Start] \nafter";
    const rtl_refused = "before\n~~~mermaid\nflowchart ZZ\nA --> B\n~~~\nafter";
    const rtl_cases = [_]struct { raw: []const u8, expected: []const u8 }{
        .{ .raw = rtl_wire, .expected = rtl_presented },
        .{ .raw = rtl_refused, .expected = rtl_refused },
    };
    for (rtl_cases) |rtl_case| {
        for (0..rtl_case.raw.len + 1) |rtl_split| {
            var rtl_stream: Stream = .{};
            var rtl_output: Writer.Allocating = .init(t.allocator);
            defer rtl_output.deinit();
            try rtl_stream.push(&rtl_output.writer, rtl_case.raw[0..rtl_split], true);
            try rtl_stream.push(&rtl_output.writer, rtl_case.raw[rtl_split..], true);
            try rtl_stream.finish(&rtl_output.writer, true, true);
            try t.expectEqualStrings(rtl_case.expected, rtl_output.written());
        }
    }
}
