//! Self-contained active-branch transcript. No scripts or external assets.
const std = @import("std");
const session_mod = @import("../agent/session.zig");

/// All output, including metadata and tool arguments, is inert escaped text.
pub fn writeFile(gpa: std.mem.Allocator, io: std.Io, sess: *const session_mod.Session, source: ?[]const u8, path: []const u8) !void {
    const ext = std.fs.path.extension(path);
    if (!std.ascii.eqlIgnoreCase(ext, ".html") and !std.ascii.eqlIgnoreCase(ext, ".htm")) return error.ExpectedHtmlPath;
    if (source) |input| {
        const dir = std.Io.Dir.cwd();
        const output_real = dir.realPathFileAlloc(io, path, gpa) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (output_real) |output| {
            defer gpa.free(output);
            const input_real = try dir.realPathFileAlloc(io, input, gpa);
            defer gpa.free(input_real);
            if (std.ascii.eqlIgnoreCase(input_real, output)) return error.ExportWouldOverwriteSession;
        }
    }
    const html = try exportHtml(gpa, sess);
    defer gpa.free(html);
    var file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{
        .replace = true,
        .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600),
    });
    defer file.deinit(io);
    try file.file.writePositionalAll(io, html, 0);
    try file.replace(io);
}

const Writer = std.Io.Writer;
const Entry = session_mod.SessionEntry;
const max_bytes = 64 * 1024 * 1024;

fn escaped(w: *Writer, text: []const u8) !void {
    var start: usize = 0;
    for (text, 0..) |c, i| {
        const replacement: []const u8 = switch (c) {
            '<' => "&lt;",
            '>' => "&gt;",
            '&' => "&amp;",
            '"' => "&quot;",
            '\'' => "&#39;",
            0...8, 11...12, 14...31, 127 => "&#xfffd;",
            else => continue,
        };
        try w.writeAll(text[start..i]);
        try w.writeAll(replacement);
        start = i + 1;
    }
    try w.writeAll(text[start..]);
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn block(w: *Writer, text: []const u8, code: bool) !void {
    if (text.len == 0) return;
    try w.writeAll(if (code) "<pre class=\"code\"><code>" else "<pre>");
    try escaped(w, text);
    try w.writeAll(if (code) "</code></pre>" else "</pre>");
}

/// Display code fences without promoting Markdown links, embedded HTML or
/// language tags to active markup. Leave delimiters intact for copying.
fn body(w: *Writer, text: []const u8, assistant: bool) !void {
    if (!assistant or text.len > 256 * 1024) return block(w, text, false);
    var start: usize = 0;
    var marker: u8 = 0;
    var width: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const end = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse text.len;
        const line = std.mem.trimEnd(u8, text[i..end], " \t\r");
        const next = if (end == text.len) end else end + 1;
        if (line.len >= 3 and (line[0] == 0x60 or line[0] == '~')) {
            var n: usize = 1;
            while (n < line.len and line[n] == line[0]) n += 1;
            if (marker == 0 and n >= 3) {
                try block(w, text[start..i], false);
                marker = line[0];
                width = n;
                start = i;
            } else if (marker == line[0] and n >= width and n == line.len) {
                try block(w, text[start..next], true);
                marker = 0;
                start = next;
            }
        }
        i = next;
    }
    try block(w, text[start..], false);
}

const Counts = struct {
    assistants: usize = 0,
    reported: usize = 0,
    tokens: u64 = 0,
    tools: usize = 0,
    failed: usize = 0,

    fn collect(branch: []const *const Entry) Counts {
        var stats = Counts{};
        for (branch) |entry| {
            if (entry.kind != .message) continue;
            if (eq(entry.role, "assistant")) {
                stats.assistants += 1;
                if (entry.usage) |u| {
                    stats.reported += 1;
                    stats.tokens +|= u.totalTokens;
                }
            } else if (eq(entry.role, "tool")) {
                stats.tools += 1;
                if (entry.is_error) stats.failed += 1;
            }
        }
        return stats;
    }

    fn write(self: Counts, w: *Writer, total: usize) !void {
        try w.print(
            \\<dl class="stats"><div><dt>Context entries</dt><dd>{d}</dd></div>
            \\<div><dt>Assistant replies</dt><dd>{d}</dd></div>
            \\<div><dt>Tool results</dt><dd>{d}</dd></div>
            \\<div><dt>Tool errors</dt><dd>{d}</dd></div>
            \\<div><dt>Reported tokens</dt><dd>
        , .{ total, self.assistants, self.tools, self.failed });
        if (self.reported == 0) {
            try w.writeAll("Unknown");
        } else {
            try w.print("{d}", .{self.tokens});
            if (self.reported < self.assistants) try w.writeAll(" <small>partial</small>");
        }
        try w.writeAll("</dd></div></dl>");
        try w.print("<small>Active branch only · Usage available for {d} of {d} assistant replies. Summary and replay entries are not new calls.</small>", .{ self.reported, self.assistants });
    }
};

fn entryHtml(gpa: std.mem.Allocator, w: *Writer, e: *const Entry, i: usize) !void {
    const assistant = eq(e.role, "assistant");
    const tool = eq(e.role, "tool");
    const class: []const u8 = if (assistant) "assistant" else if (eq(e.role, "user")) "user" else if (tool) "tool" else "other";
    try w.print("<article id=\"entry-{d}\" class=\"{s}{s}\"><h2><a href=\"#entry-{d}\">#{d}</a>", .{
        i, class, if (e.is_error) " failed" else "", i, i,
    });
    if (e.kind == .summary) {
        try w.writeAll("Summary");
    } else {
        try escaped(w, e.role);
        if (e.kind == .replay) try w.writeAll(" · replay");
    }
    if (e.tool_name) |name| {
        try w.writeAll(" · ");
        try escaped(w, name);
    }
    if (e.is_error) try w.writeAll(" · error");
    if (e.stop_reason == .length) try w.writeAll(" (output truncated)");
    if (e.label) |label| {
        try w.writeAll(" <b>");
        try escaped(w, label);
        try w.writeAll("</b>");
    }
    try w.writeAll("<small class=\"meta\">");
    try escaped(w, e.id);
    if (e.timestamp_ms) |ms| {
        if (ms >= 0 and ms <= 253402300799999) {
            const stamp = try session_mod.iso(gpa, ms);
            defer gpa.free(stamp);
            try w.print(" · <time datetime=\"{s}\">{s} {s} UTC</time>", .{ stamp, stamp[0..10], stamp[11..19] });
        }
    }
    if (e.duration_ms) |ms| try w.print(" · {d:.1} ms", .{ms});
    if (e.model) |model| {
        try w.writeAll(" · ");
        if (e.provider) |provider| {
            try escaped(w, provider);
            try w.writeByte('/');
        }
        try escaped(w, model);
    }
    try w.writeAll("</small></h2>");
    try body(w, if (e.hiddenCustom()) "[hidden custom message]" else e.content, assistant);
    if (e.tool_calls_json) |raw| {
        try w.writeAll("<details><summary>Tool calls</summary><pre>");
        try escaped(w, raw);
        try w.writeAll("</pre></details>");
    }
    if (assistant) if (e.usage) |usage| {
        try w.print("<div class=\"usage\">{d} input · {d} output · {d} cache read · {d} cache write · {d} total tokens", .{
            usage.input, usage.output, usage.cacheRead, usage.cacheWrite, usage.totalTokens,
        });
        if (usage.cost) |cost| {
            try w.print(" · {s} USD {d:.6}", .{ if (cost.totalFromProvider) "Provider total" else "Recorded estimate", cost.total });
        }
        try w.writeAll("</div>");
    };
    try w.writeAll("</article>\n");
}

pub fn exportHtml(gpa: std.mem.Allocator, sess: *const session_mod.Session) ![]u8 {
    const branch = try sess.branchEntries(gpa);
    defer gpa.free(branch);
    const stats = Counts.collect(branch);
    var html = Writer.Allocating.init(gpa);
    defer html.deinit();
    const w = &html.writer;
    try w.writeAll(
        \\<!DOCTYPE html>
        \\<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
        \\<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; form-action 'none'; base-uri 'none'">
        \\<meta name="referrer" content="no-referrer"><title>Pi session ·
    );
    try escaped(w, if (sess.name.len != 0) sess.name else sess.id);
    try w.writeAll("</title><style>" ++ @embedFile("session.css") ++ "</style></head><body id=\"top\">");
    try w.writeAll("<header><div class=\"eyebrow\">PI / SESSION TRANSCRIPT</div><h1>");
    try escaped(w, if (sess.name.len != 0) sess.name else sess.id);
    try w.writeAll("</h1>");
    if (sess.name.len != 0) {
        try w.writeAll("<small>Session: ");
        try escaped(w, sess.id);
        try w.writeAll("</small>");
    }
    try stats.write(w, branch.len);
    if (branch.len != 0) {
        try w.print("<nav aria-label=\"Transcript navigation\"><a href=\"#entry-1\">First entry</a><a href=\"#entry-{d}\">Latest entry</a>", .{branch.len});
        for (branch, 1..) |e, i| {
            if (e.label) |label| {
                try w.print("<a href=\"#entry-{d}\">", .{i});
                try escaped(w, label);
                try w.writeAll("</a>");
            }
        }
        try w.writeAll("</nav>");
    }
    try w.writeAll(
        \\</header>
        \\<input id="hideTools" type="checkbox"><label for="hideTools">Hide tools</label>
        \\<input id="hideMeta" type="checkbox"><label for="hideMeta">Hide metadata</label>
        \\<main>
    );
    if (branch.len == 0) try w.writeAll("<p>No messages on this branch.</p>");
    for (branch, 1..) |e, i| {
        try entryHtml(gpa, w, e, i);
        if (html.written().len > max_bytes) return error.ExportTooLarge;
    }
    try w.writeAll(
        \\</main><footer><a href="#top">Back to top</a> · Offline transcript. Display filters do not remove data from this file.</footer>
        \\</body></html>
        \\
    );
    if (html.written().len > max_bytes) return error.ExportTooLarge;
    return html.toOwnedSlice();
}

test "export html contains messages" {
    const gpa = std.testing.allocator;
    var s = try session_mod.Session.init(gpa, "html-1", "/tmp");
    defer s.deinit();
    _ = try s.appendMessage(null, "user", "Hello <world>", null, null);
    const html = try exportHtml(gpa, &s);
    defer gpa.free(html);
    try std.testing.expect(std.mem.indexOf(u8, html, "Hello") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "&lt;world&gt;") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "html-1") != null);
}

test "export escapes session metadata, attributes and IDs; excludes sibling branches" {
    const gpa = std.testing.allocator;
    var s = try session_mod.Session.parseJsonl(gpa,
        \\{"type":"header","id":"</title><i>","cwd":".","tipId":"<tag>"}
        \\{"type":"message","id":"other","parentId":null,"role":"user","content":"private branch"}
        \\{"type":"message","id":"<tag>","parentId":null,"role":"a\" b","content":"hello"}
    );
    defer s.deinit();
    const html = try exportHtml(gpa, &s);
    defer gpa.free(html);
    for ([_][]const u8{ "</title><i>", "<tag>", "a\" b", "private branch" }) |raw| {
        try std.testing.expect(std.mem.indexOf(u8, html, raw) == null);
    }
    try std.testing.expect(std.mem.indexOf(u8, html, "&lt;tag&gt;") != null);
}
