//! A text-only, whole-line window. Match the Pi read notices for ordinary
//! UTF-8 files. Do not read to the end of a huge file just to count lines.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const max_lines = 2000;
pub const max_bytes = 50 * 1024;
pub const total_scan_limit = 8 * 1024 * 1024;
const bom = "\xef\xbb\xbf";

pub const Reason = enum { lines, bytes };

/// Only a hard cap produces this metadata. Totals count the requested range
/// after removal of a UTF-8 BOM and CRLF conversion, not the added notice.
/// null means the scan stopped early. No file contents are duplicated here.
pub const Truncation = struct {
    truncated: bool = true,
    truncatedBy: Reason,
    totalLines: ?usize,
    totalBytes: ?usize,
    outputLines: usize,
    outputBytes: usize,
    lastLinePartial: bool = false,
    firstLineExceedsLimit: bool = false,
    maxLines: usize = max_lines,
    maxBytes: usize = max_bytes,
};

pub const Options = struct {
    offset: usize = 1,
    limit: usize = std.math.maxInt(usize),
};

pub const Result = struct {
    /// Provider-facing bytes, including any continuation notice.
    content: []u8,
    truncation: ?Truncation,
    offset: usize,
    nextOffset: ?usize,
    totalFileLines: ?usize,
    outputLines: usize,
    outputBytes: usize,

    /// Borrow only the normalized selected content, not the generated notice.
    pub fn text(page: *const Result) []const u8 {
        return page.content[0..page.outputBytes];
    }

    pub fn deinit(page: *Result, gpa: Allocator) void {
        gpa.free(page.content);
        page.* = undefined;
    }
};

const Window = struct {
    gpa: Allocator,
    offset: usize,
    limit: usize,
    count_rest: bool,
    scratch: []u8,
    output: std.ArrayList(u8) = .empty,
    number: usize = 1,
    line_bytes: usize = 0,
    last_cr: bool = false,
    emitted: usize = 0,
    reason: ?Reason = null,
    selected_rows: usize = 0,
    selected_bytes: usize = 0,
    last_empty: bool = false,

    fn selected(w: *const Window) bool {
        return w.number >= w.offset and w.number - w.offset < w.limit;
    }

    /// Caller decides whether a short scan can stop. No incomplete lines are
    /// ever shown. One candidate can span many I/O buffers.
    fn append(w: *Window, piece: []const u8) !void {
        if (!w.selected() or piece.len == 0) return;
        const old = w.line_bytes;
        w.line_bytes = try std.math.add(usize, old, piece.len);
        w.last_cr = piece[piece.len - 1] == '\r';
        if (w.reason != null) return;
        if (old < w.scratch.len) {
            const n = @min(piece.len, w.scratch.len - old);
            @memcpy(w.scratch[old..][0..n], piece[0..n]);
        }
        if (w.line_bytes > w.scratch.len) {
            if (w.emitted == 0) return error.LineExceeds50KiB;
            w.reason = if (w.emitted == max_lines) .lines else .bytes;
        }
    }

    fn finishLine(w: *Window, before_lf: bool) !void {
        defer {
            w.line_bytes = 0;
            w.last_cr = false;
        }
        if (!w.selected()) return;
        const strip: usize = if (w.number == 1 and w.line_bytes >= bom.len and std.mem.startsWith(u8, w.scratch, bom)) bom.len else 0;
        const n = w.line_bytes - strip - @as(usize, @intFromBool(w.last_cr and before_lf));
        const extra = n + @as(usize, @intFromBool(w.selected_rows != 0));
        w.selected_bytes += extra;
        w.selected_rows += 1;
        w.last_empty = n == 0;
        if (w.reason != null) return;
        if (w.emitted == max_lines) {
            w.reason = .lines;
            return;
        }
        if (extra > max_bytes - w.output.items.len) {
            if (w.emitted == 0) return error.LineExceeds50KiB;
            w.reason = .bytes;
            return;
        }
        const line = w.scratch[strip..][0..n];
        if (!std.unicode.utf8ValidateSlice(line) or std.mem.indexOfScalar(u8, line, 0) != null) return error.ExpectedUtf8Text;
        if (w.emitted != 0) try w.output.append(w.gpa, '\n');
        try w.output.appendSlice(w.gpa, line);
        w.emitted += 1;
    }

    fn push(w: *Window, chunk: []const u8) !bool {
        var data = chunk;
        while (data.len != 0) {
            const newline = std.mem.indexOfScalar(u8, data, '\n');
            try w.append(data[0 .. newline orelse data.len]);
            if (!w.count_rest and w.reason != null) return false;
            const lf = newline orelse break;
            try w.finishLine(true);
            w.number = try std.math.add(usize, w.number, 1);
            if (!w.count_rest and (w.reason != null or (w.number >= w.offset and !w.selected()))) return false;
            data = data[lf + 1 ..];
        }
        return true;
    }

    fn finish(w: *Window, complete: bool) !Result {
        if (complete) try w.finishLine(false);
        if (w.number < w.offset) return error.OffsetBeyondEndOfFile;
        // A trailing LF produces an empty final field in split("\n") and a
        // byte in the selected text, but does not add a displayed line.
        const total_lines = if (w.selected_bytes == 0) 0 else w.selected_rows - @as(usize, @intFromBool(w.last_empty));
        if (complete and w.reason == .lines and total_lines <= max_lines and w.selected_bytes <= max_bytes) {
            std.debug.assert(w.selected_rows == max_lines + 1 and w.last_empty);
            try w.output.append(w.gpa, '\n');
            w.reason = null;
            w.emitted += 1;
        }
        const next = try std.math.add(usize, w.offset, w.emitted);
        const bytes = w.output.items.len;
        var truncation: ?Truncation = null;
        if (w.reason) |reason| {
            truncation = .{
                .truncatedBy = reason,
                .totalLines = if (complete) total_lines else null,
                .totalBytes = if (complete) w.selected_bytes else null,
                .outputLines = w.emitted,
                .outputBytes = w.output.items.len,
            };
        }
        if (!complete) {
            try w.output.print(w.gpa, "\n\n[Output truncated. Continue with offset={d}.]", .{next});
        } else if (w.reason) |reason| {
            const suffix: []const u8 = if (reason == .bytes) " (50.0KB limit)" else "";
            try w.output.print(w.gpa, "\n\n[Showing lines {d}-{d} of {d}{s}. Use offset={d} to continue.]", .{ w.offset, next - 1, w.number, suffix, next });
        } else if (next <= w.number) {
            try w.output.print(w.gpa, "\n\n[{d} more lines in file. Use offset={d} to continue.]", .{ w.number - next + 1, next });
        }
        return .{
            .content = try w.output.toOwnedSlice(w.gpa),
            .truncation = truncation,
            .offset = w.offset,
            .nextOffset = if (!complete or w.reason != null or next <= w.number) next else null,
            .totalFileLines = if (complete) w.number else null,
            .outputLines = if (w.reason != null) w.emitted else total_lines,
            .outputBytes = bytes,
        };
    }
};

pub fn readDetailed(gpa: Allocator, io: Io, path: []const u8, offset: usize, limit: usize) !Result {
    return readReportingEof(gpa, io, path, offset, limit, null);
}

/// When the requested starting line is beyond EOF, give the tool enough
/// information for a useful error. Never reopen the file for a second pass.
pub fn readReportingEof(gpa: Allocator, io: Io, path: []const u8, offset: usize, limit: usize, total: ?*usize) !Result {
    if (offset == 0 or limit == 0) return error.ExpectedPositiveLineNumber;
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const info = try file.stat(io);
    if (info.kind != .file) return error.ExpectedRegularFile;
    const scratch = try gpa.alloc(u8, max_bytes + 4);
    defer gpa.free(scratch);
    var w = Window{
        .gpa = gpa,
        .offset = offset,
        .limit = limit,
        .count_rest = info.size <= total_scan_limit,
        .scratch = scratch,
    };
    errdefer w.output.deinit(gpa);
    var buffer: [16 * 1024]u8 = undefined;
    var pos: u64 = 0;
    while (pos < info.size) {
        const part = buffer[0..@min(buffer.len, info.size - pos)];
        const bytes = try file.readPositionalAll(io, part, pos);
        if (bytes != part.len) return error.FileChanged;
        pos += bytes;
        if (!try w.push(part)) return w.finish(false);
    }
    if (total) |out| out.* = w.number;
    return w.finish(true);
}

/// In-memory counterpart of the text-only read tool. No path, I/O runtime,
/// provider, callback or environment. The caller owns the resulting bytes.
pub fn preview(gpa: Allocator, source: []const u8, options: Options) !Result {
    if (options.offset == 0 or options.limit == 0) return error.ExpectedPositiveLineNumber;
    const scratch = try gpa.alloc(u8, max_bytes + 4);
    defer gpa.free(scratch);
    var w = Window{
        .gpa = gpa,
        .offset = options.offset,
        .limit = options.limit,
        .count_rest = source.len <= total_scan_limit,
        .scratch = scratch,
    };
    errdefer w.output.deinit(gpa);
    var chunks = std.mem.window(u8, source, 16 * 1024, 16 * 1024);
    while (chunks.next()) |part| {
        if (!try w.push(part)) return w.finish(false);
    }
    return w.finish(true);
}

test "read selection and counts are identical on every split including BOM, UTF-8 and CRLF" {
    const t = std.testing;
    const a = t.allocator;
    const raw = bom ++ "λx\r\nlast \u{1f9ea}\n\nextra\r\n";
    const scratch = try a.alloc(u8, max_bytes + 4);
    defer a.free(scratch);
    for (0..raw.len + 1) |i| {
        var w = Window{ .gpa = a, .offset = 1, .limit = 3, .count_rest = true, .scratch = scratch };
        defer w.output.deinit(a);
        try t.expect(try w.push(raw[0..i]));
        try t.expect(try w.push(raw[i..]));
        var page = try w.finish(true);
        defer page.deinit(a);
        try t.expectEqualStrings("λx\nlast \u{1f9ea}\n", page.text());
        try t.expectEqual(2, page.outputLines);
        try t.expectEqual(5, page.totalFileLines.?);
        try t.expectEqual(4, page.nextOffset.?);
        try t.expect(page.truncation == null);
    }
}

fn checkPreview(a: Allocator) !void {
    var page = try preview(a, "\n" ** 2000 ++ "tail", .{});
    defer page.deinit(a);
    try std.testing.expectEqual(2000, page.outputLines);
    try std.testing.expectEqual(1999, page.outputBytes);
    try std.testing.expectEqual(2001, page.nextOffset.?);
    try std.testing.expect(page.truncation.?.truncatedBy == .lines);
}

test "partial read construction frees content and temporary buffers" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkPreview, .{});
}
