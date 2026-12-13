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

pub const Edit = struct {
    oldText: []const u8,
    newText: []const u8,
};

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

const Region = struct {
    start: usize,
    end: usize,
    replacement: []const u8,
    fn before(_: void, a: Region, b: Region) bool {
        return a.start < b.start;
    }
};

fn lf(arena: Allocator, value: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, value, "\r\n") == null) return value;
    return std.mem.replaceOwned(u8, arena, value, "\r\n", "\n");
}

fn replaced(arena: Allocator, original: []const u8, edits: []const Edit) ![]const u8 {
    if (!std.unicode.utf8ValidateSlice(original) or std.mem.indexOfScalar(u8, original, 0) != null) return error.ExpectedUtf8Text;
    const has_bom = std.mem.startsWith(u8, original, bom);
    const raw = if (has_bom) original[bom.len..] else original;
    const crlf = if (std.mem.indexOfScalar(u8, raw, '\n')) |i| i > 0 and raw[i - 1] == '\r' else false;
    const normalized = try lf(arena, raw);
    const regions = try arena.alloc(Region, edits.len);
    for (edits, regions) |change, *region| {
        const before = try lf(arena, change.oldText);
        const after = try lf(arena, change.newText);
        if (before.len == 0) return error.EmptyOldText;
        if (std.mem.eql(u8, before, after)) return error.NoChanges;
        const i = std.mem.indexOf(u8, normalized, before) orelse return error.OldTextNotFound;
        if (std.mem.indexOfPos(u8, normalized, i + 1, before) != null) return error.OldTextNotUnique;
        region.* = .{ .start = i, .end = i + before.len, .replacement = after };
    }
    std.mem.sort(Region, regions, {}, Region.before);
    var pos: usize = 0;
    var out: std.ArrayList(u8) = .empty;
    if (has_bom) try out.appendSlice(arena, bom);
    for (regions) |region| {
        if (region.start < pos) return error.OverlappingEdits;
        if (region.replacement.len > max_edit_bytes -| out.items.len) return error.EditTooLarge;
        try out.appendSlice(arena, normalized[pos..region.start]);
        try out.appendSlice(arena, region.replacement);
        pos = region.end;
    }
    try out.appendSlice(arena, normalized[pos..]);
    if (out.items.len > max_edit_bytes) return error.EditTooLarge;
    const result = if (crlf) try std.mem.replaceOwned(u8, arena, out.items, "\n", "\r\n") else out.items;
    if (result.len > max_edit_bytes) return error.EditTooLarge;
    if (std.mem.eql(u8, original, result)) return error.NoChanges;
    return result;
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
    const prev = try existing(io, path) orelse return error.FileNotFound;
    if (prev.size > max_edit_bytes) return error.EditTooLarge;
    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    const arena = tmp.allocator();
    const original = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_edit_bytes));
    const data = try replaced(arena, original, edits);
    try persist(io, path, data, prev);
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
