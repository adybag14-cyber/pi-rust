//! Self-contained active-branch transcript. No scripts or external assets.
const std = @import("std");
const session_mod = @import("../agent/session.zig");

/// All output, including metadata and tool arguments, is inert escaped text.
pub fn writeFile(gpa: std.mem.Allocator, io: std.Io, sess: *const session_mod.Session, source: ?[]const u8, path: []const u8) !void {
    return writeFileWithPolicy(gpa, io, sess, source, path, null, true, false);
}

/// The CLI has already selected the exact branch and refused a terminal.
/// Render and enforce the existing HTML byte cap before writing to the pipe.
pub fn writeStdout(gpa: std.mem.Allocator, io: std.Io, sess: *const session_mod.Session) !void {
    return writeStdoutWithPolicy(gpa, io, sess, false);
}

/// Omit hidden custom rows entirely, including their identifiers and labels.
pub fn writeStdoutOmittingHiddenCustom(gpa: std.mem.Allocator, io: std.Io, sess: *const session_mod.Session) !void {
    return writeStdoutWithPolicy(gpa, io, sess, true);
}

fn writeStdoutWithPolicy(gpa: std.mem.Allocator, io: std.Io, sess: *const session_mod.Session, omit_hidden: bool) !void {
    const bytes = try exportHtmlWithPolicy(gpa, sess, null, max_bytes, omit_hidden);
    defer gpa.free(bytes);
    try std.Io.File.stdout().writeStreamingAll(io, bytes);
}

/// A piped archive has no source pathname. Publish a new document only.
pub fn writePipedFile(
    gpa: std.mem.Allocator,
    io: std.Io,
    sess: *const session_mod.Session,
    path: []const u8,
    omit_hidden: bool,
) !void {
    try writeFileWithPolicy(gpa, io, sess, null, path, null, false, omit_hidden);
}

/// Export a named ancestry without moving the active tip or touching its store.
pub fn writeBranchFile(
    gpa: std.mem.Allocator,
    io: std.Io,
    sess: *const session_mod.Session,
    source: ?[]const u8,
    path: []const u8,
    entry_id: []const u8,
) !void {
    return writeBranchFileWithHiddenCustomPolicy(gpa, io, sess, source, path, entry_id, false);
}

pub fn writeBranchFileWithHiddenCustomPolicy(
    gpa: std.mem.Allocator,
    io: std.Io,
    sess: *const session_mod.Session,
    source: ?[]const u8,
    path: []const u8,
    entry_id: []const u8,
    omit_hidden: bool,
) !void {
    if (sess.entry(entry_id) == null) return error.UnknownEntry;
    try writeFileWithPolicy(gpa, io, sess, source, path, entry_id, true, omit_hidden);
}

/// A current-session export names an omitted destination after its saved
/// archive, without assuming that a volatile session has ever been saved.
/// Only an explicitly requested destination can replace an existing file.
pub fn writeCurrentFile(
    gpa: std.mem.Allocator,
    io: std.Io,
    sess: *const session_mod.Session,
    store: ?*const session_mod.Store,
    requested: ?[]const u8,
) ![]u8 {
    return writeCurrentFileWithHiddenCustomPolicy(gpa, io, sess, store, requested, false);
}

pub fn writeCurrentFileWithHiddenCustomPolicy(
    gpa: std.mem.Allocator,
    io: std.Io,
    sess: *const session_mod.Session,
    store: ?*const session_mod.Store,
    requested: ?[]const u8,
    omit_hidden: bool,
) ![]u8 {
    const source = if (store) |current| current.path else null;
    const saved_source: ?[]const u8 = if (store) |current| if (current.exists) current.path else null else null;
    const path = if (requested) |explicit| try gpa.dupe(u8, explicit) else try currentDefaultPath(gpa, saved_source);
    errdefer gpa.free(path);
    try writeFileWithPolicy(gpa, io, sess, source, path, null, requested != null, omit_hidden);
    return path;
}

/// Pending RPC metadata has an owned, planned name but not a saved archive.
pub fn writeRpcCurrentFile(
    gpa: std.mem.Allocator,
    io: std.Io,
    sess: *const session_mod.Session,
    store: *const session_mod.Store,
    requested: ?[]const u8,
    omit_hidden: bool,
) ![]u8 {
    if (!store.awaitingRpcConversation())
        return writeCurrentFileWithHiddenCustomPolicy(gpa, io, sess, store, requested, omit_hidden);

    const source = store.path.?;
    const default_source: ?[]const u8 = if (sess.name.len != 0 or sess.parent_session != null) source else null;
    const path = if (requested) |explicit| try gpa.dupe(u8, explicit) else try currentDefaultPath(gpa, default_source);
    errdefer gpa.free(path);
    try writeFileWithSourcePolicy(gpa, io, sess, source, path, null, requested != null, omit_hidden, true);
    return path;
}

/// The offline CLI has already opened this archive, but its derived output
/// is still an inferred destination and must never replace a file.
pub fn writeArchiveDefaultFile(gpa: std.mem.Allocator, io: std.Io, sess: *const session_mod.Session, source: []const u8) ![]u8 {
    const path = try currentDefaultPath(gpa, source);
    errdefer gpa.free(path);
    try writeFileWithPolicy(gpa, io, sess, source, path, null, false, false);
    return path;
}

fn currentDefaultPath(gpa: std.mem.Allocator, saved_source: ?[]const u8) ![]u8 {
    if (saved_source) |path| {
        const stem = std.fs.path.stem(path);
        const prefix = "pi-session-";
        const extension = ".html";
        if (stem.len != 0 and stem.len <= 220 and isPrintablePath(stem)) {
            return std.fmt.allocPrint(gpa, "{s}{s}{s}", .{ prefix, stem, extension });
        }
    }
    return gpa.dupe(u8, "session.html");
}

/// Allow UTF-8 labels and ordinary path spelling, never terminal controls.
pub fn isPrintablePath(path: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(path)) return false;
    for (path, 0..) |byte, i| {
        if (byte < 0x20 or byte == 0x7f) return false;
        if (i > 0 and path[i - 1] == 0xc2 and byte >= 0x80 and byte <= 0x9f) return false;
    }
    return true;
}

/// Only the explicit print-and-export route uses this read-only preflight.
pub fn checkPrintDestination(io: std.Io, path: []const u8) !void {
    const dir = try std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(path) orelse ".", .{});
    defer dir.close(io);
    const current = dir.statFile(io, std.fs.path.basename(path), .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    if (current.kind == .directory) return error.ExpectedHtmlOutputFile;
}

/// The print route can have two distinct session paths: the input it
/// opened, and the slot reserved for its first save.
pub fn checkPrintSessionDestination(
    gpa: std.mem.Allocator,
    io: std.Io,
    store: *const session_mod.Store,
    opened_input: ?[]const u8,
    path: []const u8,
) !void {
    try rejectSessionDestination(gpa, io, opened_input, path);
    const saved = store.path orelse return;
    if (store.exists) {
        if (opened_input) |input| if (std.mem.eql(u8, input, saved)) return;
        try rejectSessionDestination(gpa, io, saved, path);
    } else {
        try rejectPendingSlot(gpa, io, saved, path);
    }
}

pub fn writePrintFile(
    gpa: std.mem.Allocator,
    io: std.Io,
    store: *const session_mod.Store,
    opened_input: ?[]const u8,
    path: []const u8,
) !void {
    try checkPrintSessionDestination(gpa, io, store, opened_input, path);
    try writeFileWithPolicy(gpa, io, &store.session, null, path, null, true, false);
}

fn sameNativeSpelling(a: []const u8, b: []const u8) bool {
    if (@import("builtin").os.tag == .windows) return std.os.windows.eqlIgnoreCaseWtf8(a, b);
    return std.mem.eql(u8, a, b);
}

/// There is no file identity yet. Only equal leaf names can denote the same
/// pending slot, and then the existing parent handles must resolve equally.
fn rejectPendingSlot(gpa: std.mem.Allocator, io: std.Io, save_path: []const u8, output: []const u8) !void {
    if (!sameNativeSpelling(std.fs.path.basename(save_path), std.fs.path.basename(output))) return;
    const cwd = std.Io.Dir.cwd();
    const save_parent = cwd.openDir(io, std.fs.path.dirname(save_path) orelse ".", .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer save_parent.close(io);
    const output_parent = try cwd.openDir(io, std.fs.path.dirname(output) orelse ".", .{});
    defer output_parent.close(io);

    const cap = std.Io.Dir.max_path_bytes;
    const paths = try gpa.alloc(u8, 2 * cap);
    defer gpa.free(paths);
    const left = paths[0..cap];
    const right = paths[cap..];
    const a = left[0..try save_parent.realPath(io, left)];
    const b = right[0..try output_parent.realPath(io, right)];
    if (sameNativeSpelling(a, b)) return error.ExportWouldOverwriteSession;
}

/// An opened input need not be the store's eventual write path.
fn rejectSessionDestination(gpa: std.mem.Allocator, io: std.Io, source: ?[]const u8, path: []const u8) !void {
    return rejectSessionDestinationWhen(gpa, io, source, path, false);
}

fn rejectSessionDestinationWhen(gpa: std.mem.Allocator, io: std.Io, source: ?[]const u8, path: []const u8, pending_rpc_slot: bool) !void {
    if (source) |input| {
        const dir = std.Io.Dir.cwd();
        const output_real = dir.realPathFileAlloc(io, path, gpa) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (output_real) |output| {
            defer gpa.free(output);
            const input_real = dir.realPathFileAlloc(io, input, gpa) catch |err| {
                if (pending_rpc_slot and err == error.FileNotFound) return;
                return err;
            };
            defer gpa.free(input_real);
            if (std.ascii.eqlIgnoreCase(input_real, output)) return error.ExportWouldOverwriteSession;
        }
    }
}

fn writeFileWithPolicy(
    gpa: std.mem.Allocator,
    io: std.Io,
    sess: *const session_mod.Session,
    source: ?[]const u8,
    path: []const u8,
    from: ?[]const u8,
    replace: bool,
    omit_hidden: bool,
) !void {
    return writeFileWithSourcePolicy(gpa, io, sess, source, path, from, replace, omit_hidden, false);
}

fn writeFileWithSourcePolicy(
    gpa: std.mem.Allocator,
    io: std.Io,
    sess: *const session_mod.Session,
    source: ?[]const u8,
    path: []const u8,
    from: ?[]const u8,
    replace: bool,
    omit_hidden: bool,
    pending_rpc_slot: bool,
) !void {
    const ext = std.fs.path.extension(path);
    if (!std.ascii.eqlIgnoreCase(ext, ".html") and !std.ascii.eqlIgnoreCase(ext, ".htm")) return error.ExpectedHtmlPath;
    if (pending_rpc_slot) try rejectPendingSlot(gpa, io, source.?, path);
    try rejectSessionDestinationWhen(gpa, io, source, path, pending_rpc_slot);
    const html = try exportHtmlWithPolicy(gpa, sess, from, max_bytes, omit_hidden);
    defer gpa.free(html);
    var file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{
        .replace = replace,
        .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600),
    });
    defer file.deinit(io);
    try file.file.writePositionalAll(io, html, 0);
    if (replace) {
        try file.replace(io);
    } else {
        try file.file.sync(io);
        try file.link(io);
    }
}

const Writer = std.Io.Writer;
const Entry = session_mod.SessionEntry;
const max_bytes = 64 * 1024 * 1024;

// Charge final bytes before growing the buffer, including escaped text,
// navigation labels, formatted fields and static markup.
const ExportWriter = struct {
    output: Writer.Allocating,
    limit: usize,

    fn requireSpace(self: *ExportWriter, len: usize) !void {
        const used = self.output.written().len;
        if (used > self.limit or len > self.limit - used) return error.ExportTooLarge;
    }

    fn writeAll(self: *ExportWriter, text: []const u8) !void {
        try self.requireSpace(text.len);
        try self.output.writer.writeAll(text);
    }

    fn writeByte(self: *ExportWriter, byte: u8) !void {
        try self.writeAll(&.{byte});
    }

    fn print(self: *ExportWriter, comptime format: []const u8, args: anytype) !void {
        try self.requireSpace(std.fmt.count(format, args));
        try self.output.writer.print(format, args);
    }
};

fn escaped(w: *ExportWriter, text: []const u8) !void {
    // An escape never reduces length. Do not scan a slice that cannot fit.
    try w.requireSpace(text.len);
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

fn block(w: *ExportWriter, text: []const u8, code: bool) !void {
    if (text.len == 0) return;
    // HTML normalizes CR and CRLF, then skips a direct LF after <pre>.
    // An empty comment keeps the first text byte from being that next token.
    const opening: []const u8 = if (code)
        "<pre class=\"code\"><code>"
    else if (text[0] == '\n' or text[0] == '\r')
        "<pre><!---->"
    else
        "<pre>";
    try w.writeAll(opening);
    try escaped(w, text);
    try w.writeAll(if (code) "</code></pre>" else "</pre>");
}

fn blankBodyLine(line: []const u8) bool {
    return std.mem.trim(u8, line, " \t\r").len == 0;
}

fn plainQuoteLine(line: []const u8) bool {
    if (!std.mem.startsWith(u8, line, "> ")) return false;
    const end = if (line[line.len - 1] == '\r') line.len - 1 else line.len;
    const prose = line[2..end];
    if (prose.len == 0 or std.mem.indexOfScalar(u8, prose, '\r') != null) return false;
    switch (prose[0]) {
        ' ', '\t', '>' => return false,
        else => {},
    }
    return !std.mem.startsWith(u8, prose, "\x60\x60\x60") and
        !std.mem.startsWith(u8, prose, "~~~");
}

// Accept an entire blank-delimited paragraph of explicit, simple quote lines.
// Keep its following blank separators with it so a new <pre> does not eat an
// initial newline from the next plain block.
fn quoteRunEnd(text: []const u8, start: usize) ?usize {
    var i = start;
    var separated = false;
    while (i < text.len) {
        const end = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse text.len;
        const line = text[i..end];
        if (blankBodyLine(line)) {
            if (i == start) return null;
            separated = true;
        } else if (separated) {
            // A stray leading CR would also disappear at a new <pre> boundary.
            return if (line[0] == '\r') null else i;
        } else if (!plainQuoteLine(line)) return null;
        i = if (end == text.len) end else end + 1;
    }
    return i;
}

/// Display fences and standalone quotes without turning Markdown links,
/// embedded HTML or language tags into markup. Keep literals for copying.
fn body(w: *ExportWriter, text: []const u8, assistant: bool) !void {
    if (!assistant or text.len > 256 * 1024) return block(w, text, false);
    const cr_only = std.mem.indexOfScalar(u8, text, '\n') == null and std.mem.indexOfScalar(u8, text, '\r') != null;
    const separator: u8 = if (cr_only) '\r' else '\n';
    var start: usize = 0;
    var fence_start: usize = 0;
    var marker: u8 = 0;
    var width: usize = 0;
    var allow_indented = true;
    var after_blank = true;
    var i: usize = 0;
    while (i < text.len) {
        const end = std.mem.indexOfScalarPos(u8, text, i, separator) orelse text.len;
        const raw_line = text[i..end];
        const paragraph_start = after_blank;
        after_blank = blankBodyLine(raw_line);
        // Only fences gain CR-only line boundaries; the whole-body quote probe is unchanged.
        if (allow_indented and marker == 0 and paragraph_start and (!cr_only or i == 0) and
            std.mem.startsWith(u8, raw_line, "> "))
        {
            if (quoteRunEnd(text, i)) |quote_end| {
                try block(w, text[start..i], false);
                try w.writeAll("<blockquote>");
                try block(w, text[i..quote_end], false);
                try w.writeAll("</blockquote>");
                start = quote_end;
                i = quote_end;
                after_blank = true;
                continue;
            }
        }
        var marker_at = i;
        while (allow_indented and marker_at - i < 3 and marker_at < end and text[marker_at] == ' ') marker_at += 1;
        const line = std.mem.trimEnd(u8, text[marker_at..end], " \t\r");
        const next = if (end == text.len) end else end + 1;
        if (line.len >= 3 and (line[0] == 0x60 or line[0] == '~')) {
            var n: usize = 1;
            while (n < line.len and line[n] == line[0]) n += 1;
            if (marker == 0 and n >= 3 and
                (line[0] != 0x60 or std.mem.indexOfScalar(u8, line[n..], 0x60) == null))
            {
                // Keep the old LF zero-margin split, not a new split on unmatched CR-only text.
                if (!cr_only and marker_at == i) {
                    try block(w, text[start..i], false);
                    start = i;
                }
                marker = line[0];
                width = n;
                fence_start = i;
            } else if (marker == line[0] and n >= width and n == line.len) {
                try block(w, text[start..fence_start], false);
                try block(w, text[fence_start..next], true);
                marker = 0;
                start = next;
            }
        }
        i = next;
        if (!cr_only and i == text.len and allow_indented and marker != 0 and text[fence_start] == ' ') {
            // An unmatched indented LF opener leaves the untouched tail to the legacy scan.
            allow_indented = false;
            marker = 0;
            i = start;
        }
    }
    try block(w, text[start..], false);
}

const Counts = struct {
    assistants: usize = 0,
    reported: usize = 0,
    tokens: ?u64 = 0,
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
                    if (stats.tokens) |known| {
                        const sum = @addWithOverflow(known, u.totalTokens);
                        stats.tokens = if (sum[1] == 0) sum[0] else null;
                    }
                }
            } else if (eq(entry.role, "tool")) {
                stats.tools += 1;
                if (entry.is_error) stats.failed += 1;
            }
        }
        return stats;
    }

    fn write(self: Counts, w: *ExportWriter, total: usize, explicit_branch: bool) !void {
        try w.print(
            \\<dl class="stats"><div><dt>Context entries</dt><dd>{d}</dd></div>
            \\<div><dt>Assistant replies</dt><dd>{d}</dd></div>
            \\<div><dt>Tool results</dt><dd>{d}</dd></div>
            \\<div><dt>Tool errors</dt><dd>{d}</dd></div>
            \\<div><dt>Reported tokens</dt><dd>
        , .{ total, self.assistants, self.tools, self.failed });
        if (self.reported == 0 or self.tokens == null) {
            try w.writeAll("Unknown");
        } else {
            try w.print("{d}", .{self.tokens.?});
            if (self.reported < self.assistants) try w.writeAll(" <small>partial</small>");
        }
        try w.writeAll("</dd></div></dl>");
        try w.print("<small>{s} branch only · Usage available for {d} of {d} assistant replies. Summary and replay entries are not new calls.</small>", .{
            if (explicit_branch) "Requested" else "Active", self.reported, self.assistants,
        });
    }
};

fn entryHtml(gpa: std.mem.Allocator, w: *ExportWriter, e: *const Entry, i: usize) !void {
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
    if (assistant and e.stop_reason == .aborted) {
        try w.writeAll(" · aborted");
    } else if (e.is_error) {
        try w.writeAll(" · error");
    }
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
    return exportHtmlWithLimit(gpa, sess, null, max_bytes);
}

fn exportHtmlWithLimit(gpa: std.mem.Allocator, sess: *const session_mod.Session, from: ?[]const u8, limit: usize) ![]u8 {
    return exportHtmlWithPolicy(gpa, sess, from, limit, false);
}

fn exportHtmlWithPolicy(gpa: std.mem.Allocator, sess: *const session_mod.Session, from: ?[]const u8, limit: usize, omit_hidden: bool) ![]u8 {
    const branch = try sess.branchEntriesAt(gpa, from);
    defer gpa.free(branch);
    const stats = Counts.collect(branch);
    const visible_len = if (omit_hidden) countRetainedEntries(branch) else branch.len;
    var html: ExportWriter = .{ .output = .init(gpa), .limit = limit };
    defer html.output.deinit();
    const w = &html;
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
    try stats.write(w, visible_len, from != null);
    if (visible_len != 0) {
        try w.print("<nav aria-label=\"Transcript navigation\"><a href=\"#entry-1\">First entry</a><a href=\"#entry-{d}\">Latest entry</a>", .{visible_len});
        var row: usize = 0;
        for (branch) |e| {
            if (omit_hidden and e.hiddenCustom()) continue;
            row += 1;
            if (e.label) |label| {
                try w.print("<a href=\"#entry-{d}\">", .{row});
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
    if (visible_len == 0) try w.writeAll("<p>No messages on this branch.</p>");
    var row: usize = 0;
    for (branch) |e| {
        if (omit_hidden and e.hiddenCustom()) continue;
        row += 1;
        try entryHtml(gpa, w, e, row);
    }
    try w.writeAll(
        \\</main><footer><a href="#top">Back to top</a> · Offline transcript. Display filters do not remove data from this file.</footer>
        \\</body></html>
        \\
    );
    return html.output.toOwnedSlice();
}

fn countRetainedEntries(branch: []const *const Entry) usize {
    var count: usize = 0;
    for (branch) |e| {
        if (!e.hiddenCustom()) count += 1;
    }
    return count;
}

test "export HTML recognizes complete assistant fences with up to three leading spaces" {
    const gpa = std.testing.allocator;
    const Fixture = struct {
        source: []const u8,
        expected: []const u8,
        assistant: bool = true,
    };
    for ([_]Fixture{
        .{
            .source = "before <&>\n ```zig<&>\r\n  <tag>&\"'\r\n   ```` \t\r\nafter\n",
            .expected = "<pre>before &lt;&amp;&gt;\n</pre><pre class=\"code\"><code> ```zig&lt;&amp;&gt;\r\n  &lt;tag&gt;&amp;&quot;&#39;\r\n   ```` \t\r\n</code></pre><pre>after\n</pre>",
        },
        .{
            .source = "   ~~~~ note\n   ~~~\n  ```not nested\n  ~~~~\t",
            .expected = "<pre class=\"code\"><code>   ~~~~ note\n   ~~~\n  ```not nested\n  ~~~~\t</code></pre>",
        },
        .{
            .source = "```\n<one>\n  ```\n  ~~~\n<two>\n~~~\n",
            .expected = "<pre class=\"code\"><code>```\n&lt;one&gt;\n  ```\n</code></pre><pre class=\"code\"><code>  ~~~\n&lt;two&gt;\n~~~\n</code></pre>",
        },
        .{
            .source = "pre\n```txt\n  <old>\n``` \t\npost",
            .expected = "<pre>pre\n</pre><pre class=\"code\"><code>```txt\n  &lt;old&gt;\n``` \t\n</code></pre><pre>post</pre>",
        },
        .{
            .source = "    ```\n<four>\n    ```\n\t~~~\n<tab>\n  \t~~~\n  > ```\n> quoted\n   > ```\n- ~~~\n- ~~~\n",
            .expected = "<pre>    ```\n&lt;four&gt;\n    ```\n\t~~~\n&lt;tab&gt;\n  \t~~~\n  &gt; ```\n&gt; quoted\n   &gt; ```\n- ~~~\n- ~~~\n</pre>",
        },
        .{
            .source = "prefix\n   ```zig\n<body>\n    ```\n \t```\n",
            .expected = "<pre>prefix\n   ```zig\n&lt;body&gt;\n    ```\n \t```\n</pre>",
        },
        .{
            .source = "prefix\n   ```not closed\n<&>\n~~~\n<old>\n~~~\nafter",
            .expected = "<pre>prefix\n   ```not closed\n&lt;&amp;&gt;\n</pre><pre class=\"code\"><code>~~~\n&lt;old&gt;\n~~~\n</code></pre><pre>after</pre>",
        },
        .{
            .source = "prefix\n~~~\n<old unclosed>\n",
            .expected = "<pre>prefix\n</pre><pre>~~~\n&lt;old unclosed&gt;\n</pre>",
        },
        .{
            .source = "  ```\n<user>\n   ```\n",
            .expected = "<pre>  ```\n&lt;user&gt;\n   ```\n</pre>",
            .assistant = false,
        },
    }) |sample| {
        var exact: ExportWriter = .{ .output = .init(gpa), .limit = sample.expected.len };
        defer exact.output.deinit();
        try body(&exact, sample.source, sample.assistant);
        try std.testing.expectEqualStrings(sample.expected, exact.output.written());

        var short: ExportWriter = .{ .output = .init(gpa), .limit = sample.expected.len - 1 };
        defer short.output.deinit();
        try std.testing.expectError(error.ExportTooLarge, body(&short, sample.source, sample.assistant));
    }
}

test "export HTML leaves backtick info containing a backtick as plain text" {
    const gpa = std.testing.allocator;
    const backtick_body = "```zig\n<tag>&\"'\n```\n";
    const Fixture = struct {
        source: []const u8,
        expected: []const u8,
        assistant: bool = true,
    };
    for ([_]Fixture{
        .{
            .source = "  ```zig`info\r\n<tag>&\"'\r\n ``` \t\r\n",
            .expected = "<pre>  ```zig`info\r\n&lt;tag&gt;&amp;&quot;&#39;\r\n ``` \t\r\n</pre>",
        },
        .{
            .source = "  ~~~~zig`info\r\n<tag>&\"'\r\n ~~~~ \t\r\n",
            .expected = "<pre class=\"code\"><code>  ~~~~zig`info\r\n&lt;tag&gt;&amp;&quot;&#39;\r\n ~~~~ \t\r\n</code></pre>",
        },
        .{
            .source = backtick_body,
            .expected = "<pre class=\"code\"><code>```zig\n&lt;tag&gt;&amp;&quot;&#39;\n```\n</code></pre>",
        },
        .{
            .source = backtick_body,
            .expected = "<pre>```zig\n&lt;tag&gt;&amp;&quot;&#39;\n```\n</pre>",
            .assistant = false,
        },
    }) |sample| {
        var exact: ExportWriter = .{ .output = .init(gpa), .limit = sample.expected.len };
        defer exact.output.deinit();
        try body(&exact, sample.source, sample.assistant);
        try std.testing.expectEqualStrings(sample.expected, exact.output.written());

        var short: ExportWriter = .{ .output = .init(gpa), .limit = sample.expected.len - 1 };
        defer short.output.deinit();
        try std.testing.expectError(error.ExportTooLarge, body(&short, sample.source, sample.assistant));
    }
}

test "export HTML recognizes complete CR-only assistant fences without widening plain rendering" {
    const t = std.testing;
    const complete = "before\r ~~~zig\r<tag>&\r ~~~\rafter";
    const Fixture = struct {
        source: []const u8,
        expected: []const u8,
        assistant: bool = true,
    };
    for ([_]Fixture{
        .{
            .source = complete,
            .expected = "<pre>before\r</pre><pre class=\"code\"><code> ~~~zig\r&lt;tag&gt;&amp;\r ~~~\r</code></pre><pre>after</pre>",
        },
        .{
            .source = "\x60\x60\x60zig\r<body>\r\x60\x60\x60\x60 \t",
            .expected = "<pre class=\"code\"><code>\x60\x60\x60zig\r&lt;body&gt;\r\x60\x60\x60\x60 \t</code></pre>",
        },
        .{
            .source = "prefix\r~~~\r<unclosed>\r",
            .expected = "<pre>prefix\r~~~\r&lt;unclosed&gt;\r</pre>",
        },
        .{
            .source = "prefix\r   \x60\x60\x60unclosed\r<plain>\r~~~\r<nested>\r~~~\rafter",
            .expected = "<pre>prefix\r   \x60\x60\x60unclosed\r&lt;plain&gt;\r~~~\r&lt;nested&gt;\r~~~\rafter</pre>",
        },
        .{
            .source = "before\r \x60\x60\x60lang\x60bad\r<tag>&\r \x60\x60\x60\rafter",
            .expected = "<pre>before\r \x60\x60\x60lang\x60bad\r&lt;tag&gt;&amp;\r \x60\x60\x60\rafter</pre>",
        },
        .{
            .source = complete,
            .expected = "<pre>before\r ~~~zig\r&lt;tag&gt;&amp;\r ~~~\rafter</pre>",
            .assistant = false,
        },
        .{
            .source = "before\n ~~~zig\r<tag>&\r ~~~\rafter",
            .expected = "<pre>before\n ~~~zig\r&lt;tag&gt;&amp;\r ~~~\rafter</pre>",
        },
        .{
            .source = "> at the end\r",
            .expected = "<blockquote><pre>&gt; at the end\r</pre></blockquote>",
        },
        .{
            .source = "before\r\r> keep as plain text",
            .expected = "<pre>before\r\r&gt; keep as plain text</pre>",
        },
    }) |sample| {
        var exact: ExportWriter = .{ .output = .init(t.allocator), .limit = sample.expected.len };
        defer exact.output.deinit();
        try body(&exact, sample.source, sample.assistant);
        try t.expectEqualStrings(sample.expected, exact.output.written());

        var short: ExportWriter = .{ .output = .init(t.allocator), .limit = sample.expected.len - 1 };
        defer short.output.deinit();
        try t.expectError(error.ExportTooLarge, body(&short, sample.source, sample.assistant));
    }
}

test "export HTML keeps original leading line breaks in plain pre blocks" {
    const t = std.testing;
    const Fixture = struct {
        source: []const u8,
        expected: []const u8,
        code: bool = false,
    };
    for ([_]Fixture{
        .{
            .source = "\n\n<!-- literal -->&",
            .expected = "<pre><!---->\n\n&lt;!-- literal --&gt;&amp;</pre>",
        },
        .{
            .source = "\r\nline\r\n",
            .expected = "<pre><!---->\r\nline\r\n</pre>",
        },
        .{
            .source = "\rline",
            .expected = "<pre><!---->\rline</pre>",
        },
        .{
            .source = "ordinary\n<&>",
            .expected = "<pre>ordinary\n&lt;&amp;&gt;</pre>",
        },
        .{
            .source = "\t\nindented",
            .expected = "<pre>\t\nindented</pre>",
        },
        .{
            .source = "\n<&>",
            .expected = "<pre class=\"code\"><code>\n&lt;&amp;&gt;</code></pre>",
            .code = true,
        },
    }) |sample| {
        var exact: ExportWriter = .{ .output = .init(t.allocator), .limit = sample.expected.len };
        defer exact.output.deinit();
        try block(&exact, sample.source, sample.code);
        try t.expectEqualStrings(sample.expected, exact.output.written());

        var short: ExportWriter = .{ .output = .init(t.allocator), .limit = sample.expected.len - 1 };
        defer short.output.deinit();
        try t.expectError(error.ExportTooLarge, block(&short, sample.source, sample.code));
    }
}

test "export HTML charges escaped bytes before growing the buffer" {
    const gpa = std.testing.allocator;
    var w: ExportWriter = .{ .output = .init(gpa), .limit = 7 };
    defer w.output.deinit();
    try escaped(&w, "&xy");
    try std.testing.expectEqualStrings("&amp;xy", w.output.written());
    try std.testing.expectError(error.ExportTooLarge, w.print("{d}", .{1}));
    try std.testing.expectEqualStrings("&amp;xy", w.output.written());

    var short: ExportWriter = .{ .output = .init(gpa), .limit = 4 };
    defer short.output.deinit();
    try std.testing.expectError(error.ExportTooLarge, escaped(&short, "&"));
    try std.testing.expectEqual(@as(usize, 0), short.output.written().len);
}

test "export HTML applies the same byte quota to the whole document" {
    const gpa = std.testing.allocator;
    var s = try session_mod.Session.parseJsonl(gpa,
        \\{"type":"header","id":"budget","name":"Owned <& title","cwd":".","tipId":"current"}
        \\{"type":"message","id":"current","parentId":null,"role":"user","content":"Owned <& body"}
    );
    defer s.deinit();
    const normal = try exportHtml(gpa, &s);
    defer gpa.free(normal);
    try std.testing.expect(std.mem.indexOf(u8, normal, "Owned &lt;&amp; title") != null);
    try std.testing.expect(std.mem.indexOf(u8, normal, "Owned &lt;&amp; body") != null);
    const exact = try exportHtmlWithLimit(gpa, &s, null, normal.len);
    defer gpa.free(exact);
    try std.testing.expectEqualStrings(normal, exact);
    try std.testing.expectError(error.ExportTooLarge, exportHtmlWithLimit(gpa, &s, null, normal.len - 1));
    try std.testing.expectError(error.ExportTooLarge, exportHtmlWithLimit(gpa, &s, null, 0));
}

test "export HTML withholds only an overflowing reported token aggregate" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var stored = try session_mod.Session.parseJsonl(gpa,
        \\{"type":"header","id":"fictional-token-totals","cwd":".","tipId":"overflow"}
        \\{"type":"message","id":"first","parentId":null,"role":"assistant","content":"fictional first","usage":{"input":0,"output":0,"totalTokens":9223372036854775807}}
        \\{"type":"message","id":"second","parentId":"first","role":"assistant","content":"fictional second","usage":{"input":0,"output":0,"totalTokens":9223372036854775807}}
        \\{"type":"message","id":"ceiling","parentId":"second","role":"assistant","content":"fictional exact bound","usage":{"input":0,"output":0,"totalTokens":1}}
        \\{"type":"message","id":"overflow","parentId":"second","role":"assistant","content":"fictional third","usage":{"input":0,"output":0,"totalTokens":9223372036854775807}}
        \\{"type":"message","id":"after-overflow","parentId":"overflow","role":"assistant","content":"fictional additional receipt","usage":{"input":0,"output":0,"totalTokens":0}}
        \\{"type":"message","id":"zero","parentId":null,"role":"assistant","content":"fictional recorded zero","usage":{"input":0,"output":0,"totalTokens":0}}
        \\{"type":"message","id":"partial","parentId":"zero","role":"assistant","content":"fictional missing receipt"}
        \\{"type":"message","id":"unreported","parentId":null,"role":"assistant","content":"fictional unknown total"}
    );
    defer stored.deinit();

    const cases = [_]struct {
        leaf: ?[]const u8,
        reported: []const u8,
        coverage: []const u8,
        usage_cards: usize,
        large_receipts: usize,
    }{
        .{ .leaf = "second", .reported = "18446744073709551614", .coverage = "2 of 2 assistant replies.", .usage_cards = 2, .large_receipts = 2 },
        .{ .leaf = "ceiling", .reported = "18446744073709551615", .coverage = "3 of 3 assistant replies.", .usage_cards = 3, .large_receipts = 2 },
        .{ .leaf = null, .reported = "Unknown", .coverage = "3 of 3 assistant replies.", .usage_cards = 3, .large_receipts = 3 },
        .{ .leaf = "after-overflow", .reported = "Unknown", .coverage = "4 of 4 assistant replies.", .usage_cards = 4, .large_receipts = 3 },
        .{ .leaf = "zero", .reported = "0", .coverage = "1 of 1 assistant replies.", .usage_cards = 1, .large_receipts = 0 },
        .{ .leaf = "partial", .reported = "0 <small>partial</small>", .coverage = "1 of 2 assistant replies.", .usage_cards = 1, .large_receipts = 0 },
        .{ .leaf = "unreported", .reported = "Unknown", .coverage = "0 of 1 assistant replies.", .usage_cards = 0, .large_receipts = 0 },
    };
    for (cases) |item| {
        const html = try exportHtmlWithLimit(gpa, &stored, item.leaf, max_bytes);
        defer gpa.free(html);
        const marker = "<dt>Reported tokens</dt><dd>";
        const at = std.mem.indexOf(u8, html, marker) orelse return error.TestUnexpectedResult;
        const after = html[at + marker.len ..];
        const stop = std.mem.indexOf(u8, after, "</dd>") orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(item.reported, after[0..stop]);

        const prefix = "Usage available for ";
        const coverage_at = std.mem.indexOf(u8, html, prefix) orelse return error.TestUnexpectedResult;
        try testing.expect(std.mem.startsWith(u8, html[coverage_at + prefix.len ..], item.coverage));
        try testing.expectEqual(item.usage_cards, std.mem.count(u8, html, "<div class=\"usage\">"));
        try testing.expectEqual(item.large_receipts, std.mem.count(u8, html, "9223372036854775807 total tokens"));
    }
    try testing.expectEqualStrings("overflow", stored.lastEntryId().?);
}

test "export HTML distinguishes aborted assistant replies on selected branches" {
    const t = std.testing;
    const gpa = t.allocator;
    var s = try session_mod.Session.parseJsonl(gpa,
        \\{"type":"header","id":"export-outcome-fixture","cwd":".","tipId":"aborted-row"}
        \\{"type":"message","id":"root","parentId":null,"role":"user","content":"Owned export question"}
        \\{"type":"message","id":"aborted-row","parentId":"root","role":"assistant","content":"interrupted body <&>","isError":true,"stopReason":"aborted"}
        \\{"type":"message","id":"error-row","parentId":"root","role":"assistant","content":"failed sibling <&>","isError":true,"stopReason":"error"}
        \\{"type":"message","id":"length-row","parentId":"root","role":"assistant","content":"limited sibling <&>","stopReason":"length"}
    );
    defer s.deinit();

    const Fixture = struct {
        from: ?[]const u8,
        article: []const u8,
        heading: []const u8,
        body_text: []const u8,
        omitted: [2][]const u8,
    };
    const failed = "<article id=\"entry-2\" class=\"assistant failed\"><h2>";
    for ([_]Fixture{
        .{
            .from = null,
            .article = failed,
            .heading = "assistant · aborted<small class=\"meta\">aborted-row</small>",
            .body_text = "<pre>interrupted body &lt;&amp;&gt;</pre>",
            .omitted = .{ "error-row", "length-row" },
        },
        .{
            .from = "error-row",
            .article = failed,
            .heading = "assistant · error<small class=\"meta\">error-row</small>",
            .body_text = "<pre>failed sibling &lt;&amp;&gt;</pre>",
            .omitted = .{ "aborted-row", "length-row" },
        },
        .{
            .from = "length-row",
            .article = "<article id=\"entry-2\" class=\"assistant\"><h2>",
            .heading = "assistant (output truncated)<small class=\"meta\">length-row</small>",
            .body_text = "<pre>limited sibling &lt;&amp;&gt;</pre>",
            .omitted = .{ "aborted-row", "error-row" },
        },
    }) |sample| {
        const html = try exportHtmlWithPolicy(gpa, &s, sample.from, max_bytes, false);
        defer gpa.free(html);
        try t.expect(std.mem.indexOf(u8, html, if (sample.from == null) "Active branch only" else "Requested branch only") != null);
        try t.expect(std.mem.indexOf(u8, html, "<pre>Owned export question</pre>") != null);
        try t.expect(std.mem.indexOf(u8, html, sample.article) != null);
        try t.expect(std.mem.indexOf(u8, html, sample.heading) != null);
        try t.expect(std.mem.indexOf(u8, html, sample.body_text) != null);
        for (sample.omitted) |excluded| try t.expect(std.mem.indexOf(u8, html, excluded) == null);
        try t.expectEqualStrings("aborted-row", s.lastEntryId().?);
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

test "export HTML quotes only standalone assistant prose without changing copied text" {
    const t = std.testing;
    const Fixture = struct {
        source: []const u8,
        expected: []const u8,
        assistant: bool = true,
    };
    const quote = "> <tag a=\"x\"> & O'Reilly\x01\r\n> [literal](https://example.invalid)\r\n\r\n";
    const escaped_quote = "&gt; &lt;tag a=&quot;x&quot;&gt; &amp; O&#39;Reilly&#xfffd;\r\n&gt; [literal](https://example.invalid)\r\n\r\n";
    for ([_]Fixture{
        .{
            .source = "before\r\n\r\n" ++ quote ++ "after",
            .expected = "<pre>before\r\n\r\n</pre><blockquote><pre>" ++ escaped_quote ++ "</pre></blockquote><pre>after</pre>",
        },
        .{
            .source = "> at the end",
            .expected = "<blockquote><pre>&gt; at the end</pre></blockquote>",
        },
        .{
            .source = quote,
            .expected = "<pre>" ++ escaped_quote ++ "</pre>",
            .assistant = false,
        },
        .{
            .source = "~~~md\n\n> fenced <&>\n\n~~~\n",
            .expected = "<pre class=\"code\"><code>~~~md\n\n&gt; fenced &lt;&amp;&gt;\n\n~~~\n</code></pre>",
        },
        .{
            .source = "> before fence\n\n~~~\n> inside fence\n~~~\n\n> after fence",
            .expected = "<blockquote><pre>&gt; before fence\n\n</pre></blockquote>" ++
                "<pre class=\"code\"><code>~~~\n&gt; inside fence\n~~~\n</code></pre>" ++
                "<pre><!---->\n</pre><blockquote><pre>&gt; after fence</pre></blockquote>",
        },
        .{
            .source = "  \x60\x60\x60unclosed\n\n> still in the legacy tail\n\n",
            .expected = "<pre>  \x60\x60\x60unclosed\n\n&gt; still in the legacy tail\n\n</pre>",
        },
        .{
            .source = "> top\n> > nested\n\n",
            .expected = "<pre>&gt; top\n&gt; &gt; nested\n\n</pre>",
        },
        .{
            .source = "> top\nlazy continuation\n> not a separate quote\n\n",
            .expected = "<pre>&gt; top\nlazy continuation\n&gt; not a separate quote\n\n</pre>",
        },
        .{
            .source = "paragraph\n> not standalone\n\n",
            .expected = "<pre>paragraph\n&gt; not standalone\n\n</pre>",
        },
        .{
            .source = "> top\n> \n> malformed run\n",
            .expected = "<pre>&gt; top\n&gt; \n&gt; malformed run\n</pre>",
        },
        .{
            .source = "> top\n> \x60\x60\x60zig\n> quoted fence\n> \x60\x60\x60\n",
            .expected = "<pre>&gt; top\n&gt; \x60\x60\x60zig\n&gt; quoted fence\n&gt; \x60\x60\x60\n</pre>",
        },
    }) |sample| {
        var exact: ExportWriter = .{ .output = .init(t.allocator), .limit = sample.expected.len };
        defer exact.output.deinit();
        try body(&exact, sample.source, sample.assistant);
        try t.expectEqualStrings(sample.expected, exact.output.written());

        var short: ExportWriter = .{ .output = .init(t.allocator), .limit = sample.expected.len - 1 };
        defer short.output.deinit();
        try t.expectError(error.ExportTooLarge, body(&short, sample.source, sample.assistant));
    }
}
