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

pub const Result = struct {
    content: []u8,
    truncation: ?Truncation,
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

    fn finish(w: *Window, complete: bool) !Result {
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
        return .{ .content = try w.output.toOwnedSlice(w.gpa), .truncation = truncation };
    }
};

pub fn readDetailed(gpa: Allocator, io: Io, path: []const u8, offset: usize, limit: usize) !Result {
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
        var data: []const u8 = part;
        while (data.len != 0) {
            const newline = std.mem.indexOfScalar(u8, data, '\n');
            try w.append(data[0 .. newline orelse data.len]);
            if (!w.count_rest and w.reason != null) return w.finish(false);
            const lf = newline orelse break;
            try w.finishLine(true);
            if (w.number == std.math.maxInt(usize)) return error.FileTooLarge;
            w.number += 1;
            if (!w.count_rest and (w.reason != null or (w.number >= offset and !w.selected()))) return w.finish(false);
            data = data[lf + 1 ..];
        }
    }
    try w.finishLine(false);
    return w.finish(true);
}
