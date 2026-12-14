//! Resolve model path spellings for existing entries. Keep creation literal:
//! a fallback must never redirect a write. All results borrow a caller arena.
const std = @import("std");
const windows = @import("builtin").os.tag == .windows;
const normalization = @import("normalization.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Located = struct {
    /// Spelling of the winning candidate, not an absolute-path expansion.
    spelling: []const u8,
    full: []const u8,
};

const Input = struct {
    text: []const u8,
    /// Preserve the authority and any suffix when reporting a varied URL.
    url: ?struct { prefix: []const u8, suffix: []const u8 } = null,

    fn parse(a: Allocator, raw: []const u8) !Input {
        if (raw.len > 128 * 1024) return error.NameTooLong;
        if (std.mem.indexOfScalar(u8, raw, 0) != null) return error.InvalidPath;
        if (!std.mem.startsWith(u8, raw, "file://")) return .{ .text = raw };
        const start = std.mem.findAnyPos(u8, raw, 7, "/?#") orelse return error.InvalidFileUrl;
        if (raw[start] != '/') return error.InvalidFileUrl;
        const host = raw[7..start];
        if (host.len != 0 and !std.ascii.eqlIgnoreCase(host, "localhost")) return error.NonLocalFileUrl;
        const end = std.mem.findAnyPos(u8, raw, start, "?#") orelse raw.len;
        // Only absolute local URLs. Never interpret a remote/UNC authority,
        // encoded separator, or escape sequence as another path component.
        if (std.mem.startsWith(u8, raw[start..end], "//")) return error.NonLocalFileUrl;
        const decoded = try a.alloc(u8, end - start);
        var n: usize = 0;
        var i = start;
        while (i < end) : (i += 1) {
            const byte = raw[i];
            if (byte == '%') {
                if (i + 2 >= end) return error.InvalidFileUrl;
                const hi = std.fmt.charToDigit(raw[i + 1], 16) catch return error.InvalidFileUrl;
                const lo = std.fmt.charToDigit(raw[i + 2], 16) catch return error.InvalidFileUrl;
                const value = hi * 16 + lo;
                if (value == 0 or value == '/' or (windows and value == '\\')) return error.InvalidFileUrl;
                decoded[n] = value;
                i += 2;
            } else {
                if (byte == '\\' or byte < 0x20) return error.InvalidFileUrl;
                decoded[n] = byte;
            }
            n += 1;
        }
        const text = decoded[0..n];
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidFileUrl;
        if (windows and (n < 4 or !std.ascii.isAlphabetic(text[1]) or text[2] != ':' or text[3] != '/')) return error.InvalidFileUrl;
        return .{ .text = text, .url = .{ .prefix = raw[0..start], .suffix = raw[end..] } };
    }

    fn spelling(self: Input, a: Allocator, variant: []const u8) ![]const u8 {
        const url = self.url orelse return variant;
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, url.prefix);
        const hex = "0123456789ABCDEF";
        for (variant) |byte| switch (byte) {
            '0'...'9', 'a'...'z', 'A'...'Z', '-', '_', '.', '!', '~', '*', '\'', '(', ')', ':', '/' => try out.append(a, byte),
            else => try out.appendSlice(a, &.{ '%', hex[byte >> 4], hex[byte & 15] }),
        };
        try out.appendSlice(a, url.suffix);
        return out.items;
    }

    fn place(self: Input, a: Allocator, cwd: []const u8, home: ?[]const u8, value: []const u8) ![]const u8 {
        var path = value;
        if (self.url != null) {
            if (windows) path = value[1..];
        } else if (value.len != 0 and value[0] == '~' and (value.len == 1 or std.fs.path.isSep(value[1]))) {
            if (home) |dir| {
                if (!std.fs.path.isAbsolute(dir)) return error.InvalidHomeDirectory;
                path = if (value.len == 1) dir else try std.fs.path.join(a, &.{ dir, value[2..] });
            }
        } else if (windows) path = try shellPath(a, value);
        if (windows and path.len >= 2 and path[1] == ':' and !std.fs.path.isAbsolute(path)) return error.DriveRelativePath;
        return try std.fs.path.resolve(a, &.{ cwd, path });
    }
};

/// Git Bash/MSYS, WSL and Cygwin drive spellings on Windows only.
fn shellPath(a: Allocator, text: []const u8) ![]const u8 {
    if (text.len < 2 or text[0] != '/' or text[1] == '/' or std.mem.indexOfScalar(u8, text, '\\') != null) return text;
    const rest = if (std.ascii.startsWithIgnoreCase(text, "/mnt/")) text[5..] else if (std.ascii.startsWithIgnoreCase(text, "/cygdrive/")) text[10..] else text[1..];
    if (rest.len == 0 or !std.ascii.isAlphabetic(rest[0]) or (rest.len > 1 and rest[1] != '/')) return text;
    const suffix = if (rest.len > 1) rest[2..] else "";
    const result = try std.fmt.allocPrint(a, "{c}:\\{s}", .{ std.ascii.toUpper(rest[0]), suffix });
    std.mem.replaceScalar(u8, result, '/', '\\');
    return result;
}

fn plainSpaces(a: Allocator, text: []const u8) ![]const u8 {
    const view = try std.unicode.Utf8View.init(text);
    var it = view.iterator();
    var out: std.ArrayList(u8) = .empty;
    var start: usize = 0;
    while (it.nextCodepointSlice()) |slice| {
        const cp = try std.unicode.utf8Decode(slice);
        switch (cp) {
            0xa0, 0x2000...0x200a, 0x202f, 0x205f, 0x3000 => {
                try out.appendSlice(a, text[start .. it.i - slice.len]);
                try out.append(a, ' ');
                start = it.i;
            },
            else => {},
        }
    }
    if (start == 0) return text;
    try out.appendSlice(a, text[start..]);
    return out.items;
}

fn screenshotSpace(a: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var start: usize = 0;
    for (text, 0..) |byte, i| {
        if (byte != ' ' or i + 4 > text.len) continue;
        const suffix = text[i + 1 ..][0..3];
        if (!std.ascii.eqlIgnoreCase(suffix, "AM.") and !std.ascii.eqlIgnoreCase(suffix, "PM.")) continue;
        try out.appendSlice(a, text[start..i]);
        try out.appendSlice(a, "\u{202f}");
        start = i + 1;
    }
    if (start == 0) return text;
    try out.appendSlice(a, text[start..]);
    return out.items;
}

fn curly(a: Allocator, text: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '\'') == null) return text;
    return try std.mem.replaceOwned(u8, a, text, "'", "\u{2019}");
}

fn variants(a: Allocator, text: []const u8) ![5][]const u8 {
    const decomposed = try normalization.nfd(a, text);
    return .{ text, try screenshotSpace(a, text), decomposed, try curly(a, text), try curly(a, decomposed) };
}

pub fn destination(a: Allocator, cwd: []const u8, home: ?[]const u8, raw: []const u8) !Located {
    const input = try Input.parse(a, raw);
    return .{ .spelling = raw, .full = try input.place(a, cwd, home, input.text) };
}

fn probe(io: Io, path: []const u8) !bool {
    _ = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => {
            // Both NT and Darwin may present a non-directory ancestor as
            // FileNotFound here. A broken parent link can do the same on
            // POSIX. Distinguish those errors from a genuinely absent name
            // before trying a different spelling (especially for edits).
            var parent = std.fs.path.dirname(path);
            var depth: usize = 0;
            while (parent) |p| : (parent = std.fs.path.dirname(p)) {
                if (depth >= 256) return error.NameTooLong;
                depth += 1;
                const dir = Io.Dir.cwd();
                const entry = dir.statFile(io, p, .{ .follow_symlinks = false }) catch |cause| switch (cause) {
                    error.FileNotFound => continue,
                    else => return cause,
                };
                const target = if (entry.kind == .sym_link) try dir.statFile(io, p, .{}) else entry;
                if (target.kind != .directory) return error.NotDir;
                break;
            }
            return false;
        },
        else => return err,
    };
    return true;
}

/// Only the caller-supplied text varies. CWD and expanded home are fixed.
/// The first (literal) path always wins a tie, including normalized aliases.
pub fn candidates(a: Allocator, cwd: []const u8, home: ?[]const u8, raw: []const u8) ![]const Located {
    const input = try Input.parse(a, raw);
    const seen = try a.alloc(Located, 10);
    seen[0] = .{ .spelling = raw, .full = try input.place(a, cwd, home, input.text) };
    for (input.text) |b| {
        if (b == '\'' or b == ' ' or b >= 0x80) break;
    } else return seen[0..1];
    var count: usize = 1;
    const plain = try plainSpaces(a, input.text);
    for ([_][]const u8{ input.text, plain }, 0..) |form, i| {
        if (i == 1 and std.mem.eql(u8, plain, input.text)) break;
        next: for (try variants(a, form)) |variant| {
            if (std.mem.eql(u8, input.text, variant)) continue;
            const path = try input.place(a, cwd, home, variant);
            for (seen[0..count]) |prior| if (std.mem.eql(u8, prior.full, path)) continue :next;
            seen[count] = .{ .spelling = try input.spelling(a, variant), .full = path };
            count += 1;
        }
    }
    return seen[0..count];
}

/// Final links, directories, denied entries and non-directory parents stop
/// the search. The operation itself still checks the selected entry.
pub fn existing(a: Allocator, io: Io, cwd: []const u8, home: ?[]const u8, raw: []const u8) !Located {
    return select(io, try candidates(a, cwd, home, raw));
}

/// An edit reserves the whole list before selecting the existing file.
pub fn select(io: Io, options: []const Located) !Located {
    std.debug.assert(options.len > 0);
    if (options.len > 1) {
        for (options) |option| if (try probe(io, option.full)) return option;
    }
    return options[0];
}

test "ordered ten-slot forms, deduplicated by location, never vary folder or home" {
    var temp = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer temp.deinit();
    const a = temp.allocator();
    const cwd = if (windows) "C:\\work\u{a0}dir" else "/work\u{a0}dir";
    const home = if (windows) "C:\\home\u{3000}dir" else "/home\u{3000}dir";
    const expected = [_][]const u8{
        "d'é\u{3000} AM.txt",
        "d'é\u{3000}\u{202f}AM.txt",
        "d'e\u{301}\u{3000} AM.txt",
        "d’é\u{3000} AM.txt",
        "d’e\u{301}\u{3000} AM.txt",
        "d'é  AM.txt",
        "d'é \u{202f}AM.txt",
        "d'e\u{301}  AM.txt",
        "d’é  AM.txt",
        "d’e\u{301}  AM.txt",
    };
    const paths = try candidates(a, cwd, home, expected[0]);
    try std.testing.expectEqual(expected.len, paths.len);
    for (paths, expected) |option, name| {
        try std.testing.expectEqualStrings(name, option.spelling);
        try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ cwd, name }), option.full);
    }
    const under_home = try candidates(a, cwd, home, "~/x\u{2000}y");
    for (under_home) |option| try std.testing.expect(std.mem.startsWith(u8, option.full, home));
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ home, "x y" }), under_home[under_home.len - 1].full);
    for ([_][]const u8{ "@test", "~literal", "~someone", "space here", "no-break\u{200b}space" }) |name| {
        const unique = try candidates(a, cwd, home, name);
        try std.testing.expectEqual(1, unique.len);
        try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ cwd, name }), unique[0].full);
    }
    const fixed = try candidates(a, cwd, home, "a\u{a0}b/../10 pm.txt");
    try std.testing.expectEqual(2, fixed.len);
    try std.testing.expectEqualStrings("a\u{a0}b/../10\u{202f}pm.txt", fixed[1].spelling);
    try std.testing.expectEqualStrings(home, (try destination(a, cwd, home, "~")).full);
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ cwd, "~", "foo" }), (try destination(a, cwd, null, "~/foo")).full);
}

test "all supported Unicode spaces and macOS screenshot variants" {
    var temp = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer temp.deinit();
    const a = temp.allocator();
    for ([_]u21{ 0xa0, 0x2000, 0x2001, 0x2002, 0x2003, 0x2004, 0x2005, 0x2006, 0x2007, 0x2008, 0x2009, 0x200a, 0x202f, 0x205f, 0x3000 }) |space| {
        var buf: [4]u8 = undefined;
        const n = try std.unicode.utf8Encode(space, &buf);
        const raw = try std.fmt.allocPrint(a, "10{s}aM.txt", .{buf[0..n]});
        const options = try candidates(a, ".", null, raw);
        try std.testing.expectEqualStrings(raw, options[0].spelling);
        var plain = false;
        var narrow = false;
        for (options, 0..) |option, i| {
            if (std.mem.eql(u8, option.spelling, "10 aM.txt")) plain = true;
            if (std.mem.eql(u8, option.spelling, "10\u{202f}aM.txt")) narrow = true;
            for (options[0..i]) |other| try std.testing.expect(!std.mem.eql(u8, option.full, other.full));
        }
        try std.testing.expect(plain and narrow);
    }
}

test "URL spellings preserve drive, percent-escaped names, authority and suffix" {
    var temp = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer temp.deinit();
    const a = temp.allocator();
    const raw = "file://localhost/C:/notes/%25%23%3F%0910%20AM.txt?download#x";
    const paths = try candidates(a, ".", null, raw);
    try std.testing.expectEqual(2, paths.len);
    try std.testing.expectEqualStrings(raw, paths[0].spelling);
    try std.testing.expectEqualStrings("file://localhost/C:/notes/%25%23%3F%0910%E2%80%AFAM.txt?download#x", paths[1].spelling);
    for (paths) |option| {
        const roundtrip = try destination(a, ".", null, option.spelling);
        try std.testing.expectEqualStrings(option.full, roundtrip.full);
    }
    for ([_][]const u8{ "file:///C:/x%2f.txt", "file:///C:/x%", "file:///C:/x%ff", "file:///C:/x%zz", "file:///C:/x%00.txt" }) |bad| {
        try std.testing.expectError(error.InvalidFileUrl, destination(a, ".", null, bad));
    }
    for ([_][]const u8{ "file://remote/C:/x", "file:////server/x" }) |remote| try std.testing.expectError(error.NonLocalFileUrl, destination(a, ".", null, remote));
    if (windows) {
        try std.testing.expectError(error.InvalidFileUrl, destination(a, ".", null, "file:///C:/a%5Cb"));
    } else {
        const url = (try candidates(a, ".", null, "file:///a%5Cb%20pm.txt"))[1];
        try std.testing.expectEqualStrings("/a\\b\u{202f}pm.txt", url.full);
        try std.testing.expectEqualStrings("file:///a%5Cb%E2%80%AFpm.txt", url.spelling);
    }
}

test "narrow drive path conversion does not rewrite ordinary absolute names" {
    var temp = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer temp.deinit();
    const a = temp.allocator();
    for ([_][]const u8{ "/c/foo/bar", "/MNT/C/foo/bar", "/cygdrive/c/foo/bar" }) |sample| {
        try std.testing.expectEqualStrings("C:\\foo\\bar", try shellPath(a, sample));
    }
    for ([_][]const u8{ "/mnt/share/x", "//host/share", "/docs/x", "/z/abc\\x", "/12", "/" }) |sample| {
        try std.testing.expectEqualStrings(sample, try shellPath(a, sample));
    }
}
