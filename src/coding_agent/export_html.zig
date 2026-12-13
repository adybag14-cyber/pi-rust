//! Export session to simple HTML transcript.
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

pub fn exportHtml(gpa: std.mem.Allocator, sess: *const session_mod.Session) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    try out.appendSlice(gpa,
        \\<!DOCTYPE html>
        \\<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
        \\<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'">
        \\<title>pi session:&#32;
    );
    try appendEscaped(gpa, &out, sess.id);
    try out.appendSlice(gpa,
        \\</title>
        \\<style>
        \\body{font-family:system-ui,sans-serif;max-width:900px;margin:2rem auto;padding:0 1rem;background:#0d1117;color:#e6edf3}
        \\.msg{border:1px solid #30363d;border-radius:8px;padding:1rem;margin:1rem 0}
        \\.role{font-weight:700;color:#58a6ff;margin-bottom:.5rem}
        \\.role.user{color:#3fb950}.role.assistant{color:#d2a8ff}.role.tool{color:#ffa657}.role.system{color:#8b949e}
        \\pre{white-space:pre-wrap;word-break:break-word;margin:0}
        \\h1{font-size:1.25rem}
        \\</style></head><body>
        \\<h1>pi session&#32;
    );
    try appendEscaped(gpa, &out, sess.id);
    if (sess.name.len > 0) {
        try out.appendSlice(gpa, " — ");
        try appendEscaped(gpa, &out, sess.name);
    }
    try out.appendSlice(gpa, "</h1>\n");

    const branch = try sess.branchEntries(gpa);
    defer gpa.free(branch);
    for (branch) |e| {
        try out.appendSlice(gpa, "<div class=\"msg\"><div class=\"role ");
        try appendEscaped(gpa, &out, e.role);
        try out.appendSlice(gpa, "\">");
        try appendEscaped(gpa, &out, e.role);
        try out.appendSlice(gpa, " <small>(");
        try appendEscaped(gpa, &out, e.id);
        try out.appendSlice(gpa, ")</small></div><pre>");
        try appendEscaped(gpa, &out, e.content);
        try out.appendSlice(gpa, "</pre>");
        if (e.tool_calls_json) |calls| {
            try out.appendSlice(gpa, "<details><summary>Tool calls</summary><pre>");
            try appendEscaped(gpa, &out, calls);
            try out.appendSlice(gpa, "</pre></details>");
        }
        try out.appendSlice(gpa, "</div>\n");
    }

    try out.appendSlice(gpa, "</body></html>\n");
    return try out.toOwnedSlice(gpa);
}

fn appendEscaped(gpa: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '<' => try out.appendSlice(gpa, "&lt;"),
            '>' => try out.appendSlice(gpa, "&gt;"),
            '&' => try out.appendSlice(gpa, "&amp;"),
            '"' => try out.appendSlice(gpa, "&quot;"),
            else => try out.append(gpa, c),
        }
    }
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
