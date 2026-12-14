//! Pi text tools: bounded line-oriented reads and all-or-nothing edits.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const max_lines = 2000;
pub const max_bytes = 50 * 1024;
const max_edit_bytes = 8 * 1024 * 1024;
const bom = "\xef\xbb\xbf";

pub const Read = struct {
    path: []const u8,
    offset: usize = 1,
    limit: usize = max_lines,
};

/// Keep at most one candidate line plus a bounded output window in memory.
/// Skip earlier lines without accumulating them, even when they are very long.
pub fn read(gpa: Allocator, io: Io, path: []const u8, offset: usize, limit: usize) ![]u8 {
    if (offset == 0 or limit == 0) return error.ExpectedPositiveLineNumber;
    const dir = Io.Dir.cwd();
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);
    const info = try file.stat(io);
    if (info.kind != .file) return error.ExpectedRegularFile;
    const window = @min(max_lines, limit);
    var buffer: [16 * 1024]u8 = undefined;
    const scratch = try gpa.alloc(u8, max_bytes + 4);
    defer gpa.free(scratch);
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(gpa);
    var pos: u64 = 0;
    var number: usize = 1;
    var emitted: usize = 0;
    var len: usize = 0;
    var truncated = false;

    scan: while (pos < info.size) {
        const bytes = try file.readPositionalAll(io, buffer[0..@min(buffer.len, info.size - pos)], pos);
        if (bytes == 0) break;
        pos += bytes;
        var data: []const u8 = buffer[0..bytes];
        while (data.len != 0) {
            if (emitted == window) {
                truncated = true;
                break :scan;
            }
            const newline = std.mem.indexOfScalar(u8, data, '\n');
            const piece = data[0 .. newline orelse data.len];
            if (number >= offset) {
                if (piece.len > scratch.len - len) {
                    if (emitted == 0) return error.LineExceeds50KiB;
                    truncated = true;
                    break :scan;
                }
                @memcpy(scratch[len..][0..piece.len], piece);
                len += piece.len;
            }
            if (newline == null and pos < info.size) break;
            if (number >= offset) {
                var line: []const u8 = scratch[0..len];
                if (number == 1 and std.mem.startsWith(u8, line, bom)) line = line[bom.len..];
                if (std.mem.endsWith(u8, line, "\r")) line = line[0 .. line.len - 1];
                if (output.items.len + line.len + @as(usize, @intFromBool(emitted != 0)) > max_bytes) {
                    if (emitted == 0) return error.LineExceeds50KiB;
                    truncated = true;
                    break :scan;
                }
                if (!std.unicode.utf8ValidateSlice(line) or std.mem.indexOfScalar(u8, line, 0) != null) return error.ExpectedUtf8Text;
                if (emitted != 0) try output.append(gpa, '\n');
                try output.appendSlice(gpa, line);
                emitted += 1;
            }
            number += 1;
            len = 0;
            if (newline) |i| data = data[i + 1 ..] else break;
        }
    }
    if (emitted == 0 and offset > 1) return error.OffsetBeyondEndOfFile;
    if (truncated) {
        const notice = try std.fmt.allocPrint(gpa, "\n\n[Output truncated. Continue with offset={d}.]", .{number});
        defer gpa.free(notice);
        try output.appendSlice(gpa, notice);
    }
    return output.toOwnedSlice(gpa);
}

const matching = @import("edit_match.zig");
pub const Edit = matching.Edit;

pub const Request = struct {
    path: []const u8,
    edits: ?[]const Edit = null,
    // Compatibility with older Pi and 0.2.x Zig clients.
    oldText: ?[]const u8 = null,
    newText: ?[]const u8 = null,
    old_string: ?[]const u8 = null,
    new_string: ?[]const u8 = null,

    pub fn changes(self: Request, single: *[1]Edit) ![]const Edit {
        const legacy = self.old_string != null or self.new_string != null;
        const current = self.oldText != null or self.newText != null;
        if (self.edits) |items| {
            if (legacy or current) return error.AmbiguousEditFormat;
            if (items.len == 0 or items.len > 256) return error.ExpectedOneTo256Edits;
            return items;
        }
        if (legacy and current) return error.AmbiguousEditFormat;
        single[0] = .{
            .oldText = self.oldText orelse self.old_string orelse return error.MissingOldText,
            .newText = self.newText orelse self.new_string orelse return error.MissingNewText,
        };
        return single;
    }
};

fn lf(arena: Allocator, value: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, value, '\r') == null) return value;
    const buf = try arena.alloc(u8, value.len);
    var used: usize = 0;
    var i: usize = 0;
    while (i < value.len) : (i += 1) {
        if (value[i] == '\r') {
            buf[used] = '\n';
            if (i + 1 < value.len and value[i + 1] == '\n') i += 1;
        } else buf[used] = value[i];
        used += 1;
    }
    return buf[0..used];
}

// For inserted lines, follow the *starting line* of this replacement,
// not the first or predominant terminator of the entire file. The final
// unterminated line inherits the previous ending. Only CR-only files
// prefer a lone CR (elsewhere it may be a control inside another line).
fn lineEnding(raw: []const u8, start: usize) []const u8 {
    const at = std.mem.indexOfScalarPos(u8, raw, start, '\n') orelse
        std.mem.lastIndexOfScalar(u8, raw[0..start], '\n') orelse
        return if (std.mem.indexOfScalar(u8, raw, '\r') != null) "\r" else "\n";
    return if (at != 0 and raw[at - 1] == '\r') "\r\n" else "\n";
}

fn appendPart(a: Allocator, out: *std.ArrayList(u8), bytes: []const u8) !void {
    if (bytes.len == 0) return;
    // A retained CR and a newly adjacent LF represent *two* breaks. A
    // literal join would merge them and silently disagree with the diff.
    const seam = out.items.len != 0 and out.items[out.items.len - 1] == '\r' and bytes[0] == '\n';
    if (bytes.len + @as(usize, @intFromBool(seam)) > max_edit_bytes -| out.items.len) return error.EditTooLarge;
    if (seam) try out.append(a, '\n');
    try out.appendSlice(a, bytes);
}

pub const EditDetails = struct {
    diff: []const u8,
    firstChangedLine: usize,
    truncated: bool,

    pub fn deinit(self: EditDetails, gpa: Allocator) void {
        gpa.free(self.diff);
    }
};

// A display of the exact submitted replacement spans, not a patch or a
// second copy of the surrounding file. Never sent as model context.
const Diff = struct {
    buf: [8192]u8 = undefined,
    len: usize = 0,
    old_line: usize = 1,
    new_line: usize = 1,
    first: ?usize = null,
    truncated: bool = false,

    fn snapshot(self: *const Diff, gpa: Allocator) !EditDetails {
        return .{
            .diff = try gpa.dupe(u8, self.buf[0..self.len]),
            .firstChangedLine = self.first.?,
            .truncated = self.truncated,
        };
    }

    fn lines(self: *Diff, mark: u8, first: usize, content: []const u8) void {
        var start: usize = 0;
        var line_number = first;
        while (start < content.len) {
            const end = std.mem.findScalarPos(u8, content, start, '\n') orelse content.len;
            const line = content[start..end];
            var bytes = @min(line.len, 512);
            while (bytes > 0 and bytes < line.len and line[bytes] & 0xc0 == 0x80) bytes -= 1;
            const suffix: []const u8 = if (bytes < line.len) " [truncated]" else "";
            if (bytes != line.len) self.truncated = true;
            const output = std.fmt.bufPrint(self.buf[self.len..], "{c}{d} {s}{s}\n", .{ mark, line_number, line[0..bytes], suffix }) catch {
                self.truncated = true;
                return;
            };
            self.len += output.len;
            line_number += 1;
            start = end + 1;
        }
    }

    fn change(self: *Diff, skipped: []const u8, before: []const u8, after: []const u8) void {
        const gap = std.mem.count(u8, skipped, "\n");
        self.old_line += gap;
        self.new_line += gap;
        const shared = std.mem.findDiff(u8, before, after) orelse unreachable;
        if (self.first == null) self.first = self.old_line + std.mem.count(u8, before[0..shared], "\n");
        self.lines('-', self.old_line, before);
        self.lines('+', self.new_line, after);
        self.old_line += std.mem.count(u8, before, "\n");
        self.new_line += std.mem.count(u8, after, "\n");
    }
};

// Map increasing offsets in an LF-normalized view back to the original
// bytes in one pass. Only replacement spans adopt the file's newline style.
fn advance(raw: []const u8, pos: usize, count: usize) usize {
    var at = pos;
    for (0..count) |_| {
        if (raw[at] == '\r' and at + 1 < raw.len and raw[at + 1] == '\n') at += 1;
        at += 1;
    }
    return at;
}

fn replaced(arena: Allocator, original: []const u8, edits: []const Edit) ![]const u8 {
    return plan(arena, original, edits, null);
}

fn plan(arena: Allocator, original: []const u8, edits: []const Edit, preview: ?*Diff) ![]const u8 {
    return planWith(arena, original, edits, preview, false);
}

fn planWith(arena: Allocator, original: []const u8, edits: []const Edit, preview: ?*Diff, fuzzy: bool) ![]const u8 {
    if (edits.len == 0 or edits.len > 256) return error.ExpectedOneTo256Edits;
    if (original.len > max_edit_bytes) return error.EditTooLarge;
    var old_total: usize = 0;
    var new_total: usize = 0;
    for (edits) |change| {
        if (change.oldText.len > max_edit_bytes - old_total or change.newText.len > max_edit_bytes - new_total) return error.EditTooLarge;
        old_total += change.oldText.len;
        new_total += change.newText.len;
    }
    if (!std.unicode.utf8ValidateSlice(original) or std.mem.indexOfScalar(u8, original, 0) != null) return error.ExpectedUtf8Text;
    const has_bom = std.mem.startsWith(u8, original, bom);
    const raw = if (has_bom) original[bom.len..] else original;
    const normalized = try lf(arena, raw);
    const changes = try arena.alloc(Edit, edits.len);
    for (edits, changes) |change, *view| {
        for ([_][]const u8{ change.oldText, change.newText }) |text| {
            if (!std.unicode.utf8ValidateSlice(text) or std.mem.indexOfScalar(u8, text, 0) != null) return error.ExpectedUtf8Text;
        }
        view.* = .{ .oldText = try lf(arena, change.oldText), .newText = try lf(arena, change.newText) };
    }
    const regions = try matching.locate(arena, normalized, changes, fuzzy);
    var pos: usize = 0;
    var raw_pos: usize = 0;
    var out: std.ArrayList(u8) = .empty;
    if (has_bom) try out.appendSlice(arena, bom);
    for (regions) |region| {
        const raw_start = advance(raw, raw_pos, region.start - pos);
        const raw_end = advance(raw, raw_start, region.end - region.start);
        try appendPart(arena, &out, raw[raw_pos..raw_start]);
        const next = region.replacement;
        if (next.len > max_edit_bytes -| out.items.len) return error.EditTooLarge;
        const ending = if (std.mem.indexOfScalar(u8, next, '\n') == null) "\n" else lineEnding(raw, raw_start);
        const converted = if (std.mem.eql(u8, ending, "\n")) next else try std.mem.replaceOwned(u8, arena, next, "\n", ending);
        try appendPart(arena, &out, converted);
        if (preview) |diff| diff.change(normalized[pos..region.start], normalized[region.start..region.end], next);
        pos = region.end;
        raw_pos = raw_end;
    }
    try appendPart(arena, &out, raw[raw_pos..]);
    const result = out.items;
    if (std.mem.eql(u8, original, result)) return error.NoChanges;
    return result;
}

pub const EditOptions = struct {
    /// Permit conservative Unicode comparison without rewriting unmatched text.
    fuzzy: bool = false,
};

pub const EditPreview = struct {
    content: []u8,
    details: EditDetails,

    pub fn deinit(self: *EditPreview, gpa: Allocator) void {
        gpa.free(self.content);
        self.details.deinit(gpa);
        self.* = undefined;
    }
};

/// Compute exactly the bytes and bounded replacement preview the file tool
/// would use. This does not open a file, invoke a model, or mutate the input.
/// The caller owns both outputs via EditPreview.deinit.
pub fn previewEdits(gpa: Allocator, original: []const u8, edits: []const Edit, options: EditOptions) !EditPreview {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var preview = Diff{};
    const projected = try planWith(scratch.allocator(), original, edits, &preview, options.fuzzy);
    const content = try gpa.dupe(u8, projected);
    errdefer gpa.free(content);
    return .{ .content = content, .details = try preview.snapshot(gpa) };
}

/// Do not replace a link with a new file, silently split hard links, or
/// truncate an existing file before all validation and writes have succeeded.
fn existing(io: Io, path: []const u8) !?Io.File.Stat {
    const dir = Io.Dir.cwd();
    const info = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (info.kind != .file or info.nlink > 1) return error.ExpectedUnlinkedRegularFile;
    try dir.access(io, path, .{ .write = true });
    return info;
}

fn persist(io: Io, path: []const u8, bytes: []const u8, prev: ?Io.File.Stat) !void {
    var file = try Io.Dir.cwd().createFileAtomic(io, path, .{
        .make_path = true,
        .replace = prev != null,
        .permissions = if (prev) |stat| stat.permissions else .default_file,
    });
    defer file.deinit(io);
    try file.file.writePositionalAll(io, bytes, 0);
    try file.file.sync(io);
    if (prev) |start| {
        const latest = try existing(io, path) orelse return error.FileChanged;
        if (latest.inode != start.inode or latest.mtime.nanoseconds != start.mtime.nanoseconds or latest.size != start.size) return error.FileChanged;
        try file.replace(io);
    } else try file.link(io);
}

pub fn write(io: Io, path: []const u8, bytes: []const u8) !void {
    return persist(io, path, bytes, try existing(io, path));
}

pub fn edit(gpa: Allocator, io: Io, path: []const u8, edits: []const Edit) !void {
    const details = try editDetailed(gpa, io, path, edits);
    details.deinit(gpa);
}

pub fn editDetailed(gpa: Allocator, io: Io, path: []const u8, edits: []const Edit) !EditDetails {
    return editWith(gpa, io, path, edits, false);
}

pub fn editWith(gpa: Allocator, io: Io, path: []const u8, edits: []const Edit, fuzzy: bool) !EditDetails {
    const prev = try existing(io, path) orelse return error.FileNotFound;
    if (prev.size > max_edit_bytes) return error.EditTooLarge;
    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    const arena = tmp.allocator();
    const original = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_edit_bytes));
    var preview: Diff = .{};
    const data = try planWith(arena, original, edits, &preview, fuzzy);
    const details = try preview.snapshot(gpa);
    errdefer details.deinit(gpa);
    try persist(io, path, data, prev);
    return details;
}

test "edit batches refer to the original; BOM, CRLF, empty replacements are preserved" {
    var tmp = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer tmp.deinit();
    const result = try replaced(tmp.allocator(), bom ++ "one\r\ntwo\r\nthree\r\n", &.{
        .{ .oldText = "three\n", .newText = "" },
        .{ .oldText = "one\ntwo", .newText = "two\nthree" },
    });
    try std.testing.expectEqualStrings(bom ++ "two\r\nthree\r\n", result);
    try std.testing.expectError(error.OverlappingEdits, replaced(tmp.allocator(), "abcd", &.{
        .{ .oldText = "abc", .newText = "a" },
        .{ .oldText = "cd", .newText = "z" },
    }));
    try std.testing.expectError(error.OldTextNotUnique, replaced(tmp.allocator(), "aaa", &.{
        .{ .oldText = "aa", .newText = "b" },
    }));
    try std.testing.expectError(error.EmptyOldText, replaced(tmp.allocator(), "abc", &.{
        .{ .oldText = "", .newText = "b" },
    }));
}

test "paged read skips arbitrarily long lines and never splits UTF-8" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    const path = try std.fs.path.join(gpa, &.{ root, "window" });
    defer gpa.free(path);
    try write(io, path, "z" ** (max_bytes + 125) ++ "\r\nsecond\r\nthird\nlast");
    try std.testing.expectError(error.LineExceeds50KiB, read(gpa, io, path, 1, 1));
    const mid = try read(gpa, io, path, 2, 2);
    defer gpa.free(mid);
    try std.testing.expect(std.mem.startsWith(u8, mid, "second\nthird"));
    try std.testing.expect(std.mem.indexOf(u8, mid, "offset=4") != null);
    const last = try read(gpa, io, path, 4, 1);
    defer gpa.free(last);
    try std.testing.expectEqualStrings("last", last);
    try std.testing.expectError(error.OffsetBeyondEndOfFile, read(gpa, io, path, 5, 1));
    try std.testing.expectError(error.ExpectedPositiveLineNumber, read(gpa, io, path, 0, 1));
}

test "edit preserves mixed newlines and exposes only submitted replacements" {
    var temp = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer temp.deinit();
    var preview = Diff{};
    const data = try plan(temp.allocator(), bom ++ "intro\r\nfirst\nsecond\nhidden\r\nold\nend\r\n", &.{
        .{ .oldText = "old", .newText = "replaced" },
        .{ .oldText = "first\r\nsecond", .newText = "first\nchanged\ninserted" },
    }, &preview);
    try std.testing.expectEqualStrings(bom ++ "intro\r\nfirst\nchanged\ninserted\nhidden\r\nreplaced\nend\r\n", data);
    try std.testing.expectEqualStrings("-2 first\n-3 second\n+2 first\n+3 changed\n+4 inserted\n-5 old\n+6 replaced\n", preview.buf[0..preview.len]);
    try std.testing.expectEqual(3, preview.first);
    try std.testing.expect(!preview.truncated);
    try std.testing.expectError(error.ExpectedUtf8Text, replaced(temp.allocator(), "safe", &.{.{ .oldText = "safe", .newText = "unsafe\x00" }}));
}

test "large or Unicode replacement previews are safely bounded" {
    var preview = Diff{};
    preview.change("", "before", "🪐" ** 500 ++ "\n" ++ "next λ\n" ** 1000);
    try std.testing.expect(preview.truncated);
    try std.testing.expect(preview.len <= 8192);
    try std.testing.expect(std.unicode.utf8ValidateSlice(preview.buf[0..preview.len]));
}

test "mixed line endings, classic CR, last-line inheritance and splice seams" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const mixed = try replaced(a, "lf1\nlf2\ncr1\r\ncr2\r\n", &.{
        .{ .oldText = "lf1\n", .newText = "A\nB\n" },
        .{ .oldText = "cr1\n", .newText = "C\nD\n" },
    });
    try std.testing.expectEqualStrings("A\nB\nlf2\nC\r\nD\r\ncr2\r\n", mixed);
    const cases = [_][4][]const u8{
        .{ "a\rb\nc", "b", "\nB", "a\r\n\nB\nc" },
        .{ "a\rb\nc", "b", "", "a\r\n\nc" },
        .{ "a\rb\rc", "b\n", "B\nC\n", "a\rB\rC\rc" },
        .{ "a\nb\r\nc", "c", "c\nd", "a\nb\r\nc\r\nd" },
        .{ "a\r\nb\nc", "c", "c\rd", "a\r\nb\nc\nd" },
        .{ "a\nb\r\nc", "b\r\n", "x\ry\n", "a\nx\r\ny\r\nc" },
    };
    for (cases) |row| {
        const changed = try replaced(a, row[0], &.{.{ .oldText = row[1], .newText = row[2] }});
        try std.testing.expectEqualStrings(row[3], changed);
    }
    try std.testing.expectError(error.OldTextNotUnique, replaced(a, "x\rx\r\n", &.{.{ .oldText = "x\n", .newText = "b" }}));
}

test "mixed terminator splices normalize to their projected diff over 4096 placements" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const endings = [_][]const u8{ "\n", "\r", "\r\n", "" };
    const inserts = [_][]const u8{ "", "Y", "\n", "\nZ", "X\n", "\n\n", "A\r\nB", "A\rB\n" };
    // Exhaustively cover five independent boundaries, with and without
    // surrounding text and a choice of generated replacement for each row.
    for (0..4096) |i| {
        defer _ = scratch.reset(.retain_capacity);
        const left = try std.mem.concat(a, u8, &.{
            if (i & 1024 == 0) "before" else "",
            endings[i & 3],
            "a",
            endings[(i >> 2) & 3],
            endings[(i >> 4) & 3],
        });
        const right = try std.mem.concat(a, u8, &.{
            endings[(i >> 6) & 3],
            if (i & 2048 == 0) "after" else "",
            endings[(i >> 8) & 3],
        });
        const source = try std.mem.concat(a, u8, &.{ left, "target", right });
        const replacement = inserts[(i * 37 + i / 7) % inserts.len];
        const expected = try std.mem.concat(a, u8, &.{ try lf(a, left), try lf(a, replacement), try lf(a, right) });
        const actual = try replaced(a, source, &.{.{ .oldText = "target", .newText = replacement }});
        try std.testing.expectEqualStrings(expected, try lf(a, actual));
    }
}

test "normalization-assisted edits preserve unrelated compatibility characters and newline styles" {
    var tmp = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer tmp.deinit();
    const a = tmp.allocator();
    const input = bom ++ "a\r\nfoo   \r\nb\n“ﬁeld” … Cafe\u{301}\u{2009}–\u{a0}code   \n";
    const result = try planWith(a, input, &.{
        .{ .oldText = "foo\n", .newText = "FOO\n" },
        .{ .oldText = "field", .newText = "entry" },
        .{ .oldText = "Café - code", .newText = "SDK" },
    }, null, true);
    try std.testing.expectEqualStrings(bom ++ "a\r\nFOO\r\nb\n“entry” … SDK   \n", result);
}

fn previewAllocationTest(gpa: Allocator) !void {
    var result = try previewEdits(gpa, "x\r\nﬁle", &.{.{ .oldText = "file", .newText = "portable" }}, .{ .fuzzy = true });
    defer result.deinit(gpa);
    try std.testing.expectEqualStrings("x\r\nportable", result.content);
    try std.testing.expectEqual(2, result.details.firstChangedLine);
}

test "preview releases both results on partial allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, previewAllocationTest, .{});
}
