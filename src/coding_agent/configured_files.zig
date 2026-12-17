//! Bounded ordinary settings-resource files. Caller owns trust and type parsing.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Kind = enum {
    prompt,
    theme,
    skill,

    fn key(self: Kind) []const u8 {
        return switch (self) {
            .prompt => "prompts",
            .theme => "themes",
            .skill => "skills",
        };
    }

    fn extension(self: Kind) []const u8 {
        return switch (self) {
            .prompt, .skill => ".md",
            .theme => ".json",
        };
    }

    fn fileLimit(self: Kind) usize {
        return switch (self) {
            .prompt, .skill => 512 * 1024,
            .theme => 64 * 1024,
        };
    }

    fn invalidList(self: Kind) error{ InvalidConfiguredPromptList, InvalidConfiguredThemeList, InvalidConfiguredSkillList } {
        return switch (self) {
            .prompt => error.InvalidConfiguredPromptList,
            .theme => error.InvalidConfiguredThemeList,
            .skill => error.InvalidConfiguredSkillList,
        };
    }

    fn invalidPath(self: Kind) error{ InvalidConfiguredPromptPath, InvalidConfiguredThemePath, InvalidConfiguredSkillPath } {
        return switch (self) {
            .prompt => error.InvalidConfiguredPromptPath,
            .theme => error.InvalidConfiguredThemePath,
            .skill => error.InvalidConfiguredSkillPath,
        };
    }
};

pub const File = struct { path: []u8, bytes: []u8 };

pub fn deinit(gpa: Allocator, files: []File) void {
    for (files) |file| {
        gpa.free(file.path);
        gpa.free(file.bytes);
    }
    gpa.free(files);
}
const max_configured = 32;

fn pathValid(path: []const u8, suffix: []const u8) bool {
    if (path.len == 0 or path.len > 384 or !std.mem.endsWith(u8, path, suffix)) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    var count: usize = 0;
    while (parts.next()) |part| {
        count += 1;
        if (count > 8 or part.len == 0 or part.len > 96 or !std.ascii.isAlphanumeric(part[0]) or part[part.len - 1] == '.') return false;
        for (part) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-' and ch != '.') return false;
        // Reject DOS device components on every platform so a config is portable.
        const stem = part[0 .. std.mem.indexOfScalar(u8, part, '.') orelse part.len];
        for ([_][]const u8{ "con", "prn", "aux", "nul" }) |device| if (std.ascii.eqlIgnoreCase(stem, device)) return false;
        if (stem.len == 4 and (std.ascii.eqlIgnoreCase(stem[0..3], "com") or
            std.ascii.eqlIgnoreCase(stem[0..3], "lpt")) and std.ascii.isDigit(stem[3])) return false;
    }
    return true;
}

/// Open the same ordinary file that is read. Neither directory hops nor
/// the leaf are followed, and a descriptor is checked before reading.
fn readConfigured(gpa: Allocator, io: Io, dir: Io.Dir, name: []const u8, limit: usize, optional: bool) !?[]u8 {
    const entry = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => if (optional) return null else return error.ConfiguredResourceMissing,
        else => return err,
    };
    if (entry.kind != .file) {
        if (optional) return null;
        return error.ConfiguredResourceNotOrdinaryFile;
    }
    var file = try dir.openFile(io, name, .{ .allow_directory = false, .follow_symlinks = false });
    defer file.close(io);
    // Zig 0.16 Threaded opens these Windows handles asynchronously to keep
    // the reparse point closed. Preserve that mode in its positional reader.
    if (@import("builtin").os.tag == .windows) file.flags.nonblocking = true;
    const opened = try file.stat(io);
    if (opened.kind != .file) return error.ConfiguredResourceNotOrdinaryFile;
    if (opened.size > limit) return error.ConfiguredResourceTooLarge;
    var buffer: [8192]u8 = undefined;
    var reader: Io.File.Reader = .init(file, io, &buffer);
    return try reader.interface.allocRemaining(gpa, .limited(limit));
}

fn readConfiguredPath(gpa: Allocator, io: Io, dir: Io.Dir, path: []const u8, limit: usize) ![]u8 {
    if (std.mem.indexOfScalar(u8, path, '/')) |cut| {
        const next = try dir.openDir(io, path[0..cut], .{ .follow_symlinks = false });
        defer next.close(io);
        return readConfiguredPath(gpa, io, next, path[cut + 1 ..], limit);
    }
    return (try readConfigured(gpa, io, dir, path, limit, false)) orelse return error.ConfiguredResourceMissing;
}

/// An explicit settings list inside one verified local settings directory.
/// Does not interpret glob patterns or load executable resources.
pub fn load(gpa: Allocator, io: Io, base: []const u8, kind: Kind, budget: usize) ![]File {
    const dir = Io.Dir.cwd().openDir(io, base, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.SymLinkLoop => return &.{},
        else => return err,
    };
    defer dir.close(io);
    const raw = (try readConfigured(gpa, io, dir, "settings.json", 1024 * 1024, true)) orelse return &.{};
    defer gpa.free(raw);
    const bom = "\xef\xbb\xbf";
    const source = if (std.mem.startsWith(u8, raw, bom)) raw[bom.len..] else raw;
    var cfg = try std.json.parseFromSlice(std.json.Value, gpa, source, .{});
    defer cfg.deinit();
    if (cfg.value != .object) return error.InvalidSettings;
    const list = cfg.value.object.get(kind.key()) orelse return &.{};
    if (list != .array or list.array.items.len > @min(max_configured, budget)) return kind.invalidList();

    var files: std.ArrayList(File) = .empty;
    errdefer {
        for (files.items) |file| {
            gpa.free(file.path);
            gpa.free(file.bytes);
        }
        files.deinit(gpa);
    }
    var remaining: usize = 2 * 1024 * 1024;
    for (list.array.items) |item| {
        if (item != .string or !pathValid(item.string, kind.extension())) return kind.invalidPath();
        const full = try std.fs.path.join(gpa, &.{ base, item.string });
        errdefer gpa.free(full);
        const bytes = try readConfiguredPath(gpa, io, dir, item.string, @min(kind.fileLimit(), remaining));
        errdefer gpa.free(bytes);
        remaining -= bytes.len;
        try files.append(gpa, .{ .path = full, .bytes = bytes });
    }
    return files.toOwnedSlice(gpa);
}

test "configured prompt paths accept portable exact relative Markdown only" {
    const t = std.testing;
    for ([_][]const u8{ "note.md", "notes/Review-v2.md", "templates/v2.0/guide_2.md" }) |path| try t.expect(pathValid(path, ".md"));
    for ([_][]const u8{
        "",            "/base/path.md", "C:note.md",      "../note.md",           "v/../note.md",     "./note.md",   "v\\note.md",
        "!name.md",    "+name.md",      "-name.md",       "notes/*.md",           "note.txt",         "notes//a.md", "con.md",
        "AUX/note.md", "com3.md",       "notes./name.md", "a/b/c/d/e/f/g/h/i.md", ".hidden/guide.md",
    }) |path| try t.expect(!pathValid(path, ".md"));
}

test "configured theme paths use exact JSON files and no patterns" {
    const t = std.testing;
    try t.expect(pathValid("theming/palette.json", ".json"));
    try t.expect(!pathValid("theming/palette.json", ".md"));
    try t.expect(!pathValid("theming/palette.md", ".json"));
    try t.expect(!pathValid("theming/*.json", ".json"));
}
