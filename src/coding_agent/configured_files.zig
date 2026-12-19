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
const max_directory_entries = 512;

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

const Collector = struct {
    gpa: Allocator,
    io: Io,
    kind: Kind,
    limit: usize,
    remaining: usize = 2 * 1024 * 1024,
    files: std.ArrayList(File) = .empty,

    fn discard(self: *Collector) void {
        for (self.files.items) |file| {
            self.gpa.free(file.path);
            self.gpa.free(file.bytes);
        }
        self.files.deinit(self.gpa);
    }

    fn append(self: *Collector, dir: Io.Dir, base: []const u8, leaf: []const u8, optional: bool) !void {
        const full = try std.fs.path.join(self.gpa, &.{ base, leaf });
        errdefer self.gpa.free(full);
        for (self.files.items) |file| {
            const same = if (@import("builtin").os.tag == .windows)
                std.ascii.eqlIgnoreCase(file.path, full)
            else
                std.mem.eql(u8, file.path, full);
            if (same) {
                self.gpa.free(full);
                return;
            }
        }
        const data = try readConfigured(self.gpa, self.io, dir, leaf, @min(self.kind.fileLimit(), self.remaining), optional);
        const bytes = data orelse {
            if (!optional) return error.ConfiguredResourceMissing;
            self.gpa.free(full);
            return;
        };
        errdefer self.gpa.free(bytes);
        if (self.files.items.len == self.limit) return self.kind.invalidList();
        try self.files.append(self.gpa, .{ .path = full, .bytes = bytes });
        self.remaining -= bytes.len;
    }

    fn declared(self: *Collector, dir: Io.Dir, base: []const u8, relative: []const u8) anyerror!void {
        if (std.mem.indexOfScalar(u8, relative, '/')) |cut| {
            const next = try dir.openDir(self.io, relative[0..cut], .{ .follow_symlinks = false });
            defer next.close(self.io);
            const full = try std.fs.path.join(self.gpa, &.{ base, relative[0..cut] });
            defer self.gpa.free(full);
            return self.declared(next, full, relative[cut + 1 ..]);
        }
        const entry = dir.statFile(self.io, relative, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return error.ConfiguredResourceMissing,
            else => return err,
        };
        switch (entry.kind) {
            .file => {
                if (!std.mem.endsWith(u8, relative, self.kind.extension())) return self.kind.invalidPath();
                try self.append(dir, base, relative, false);
            },
            .directory => {
                var children = try dir.openDir(self.io, relative, .{ .follow_symlinks = false, .iterate = true });
                defer children.close(self.io);
                const full = try std.fs.path.join(self.gpa, &.{ base, relative });
                defer self.gpa.free(full);
                try self.scan(children, full);
            },
            else => return error.ConfiguredResourceNotOrdinaryFile,
        }
    }

    const Candidate = struct {
        name: []const u8,
        directory: bool,

        fn less(_: void, a: Candidate, b: Candidate) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    };

    fn scan(self: *Collector, directory: Io.Dir, base: []const u8) !void {
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        var candidates: std.ArrayList(Candidate) = .empty;
        var it = directory.iterate();
        var count: usize = 0;
        while (try it.next(self.io)) |child| {
            count += 1;
            if (count > max_directory_entries) return error.ConfiguredResourceDirectoryTooLarge;
            const is_skill_dir = self.kind == .skill and child.kind == .directory;
            if (!is_skill_dir and child.kind != .file) continue;
            if (!pathValid(child.name, if (is_skill_dir) "" else self.kind.extension())) continue;
            try candidates.append(a, .{ .name = try a.dupe(u8, child.name), .directory = is_skill_dir });
        }
        std.mem.sortUnstable(Candidate, candidates.items, {}, Candidate.less);
        for (candidates.items) |child| {
            if (child.directory) {
                const next = try directory.openDir(self.io, child.name, .{ .follow_symlinks = false });
                defer next.close(self.io);
                const full = try std.fs.path.join(a, &.{ base, child.name });
                // Only the conventional leaf is inspected. No recursion,
                // links, executable manifests, or Markdown side files.
                try self.append(next, full, "SKILL.md", true);
            } else {
                try self.append(directory, base, child.name, false);
            }
        }
    }
};

/// A bounded list of ordinary files and explicitly named subdirectories
/// inside one verified settings directory. No globs or external roots.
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

    var collector: Collector = .{ .gpa = gpa, .io = io, .kind = kind, .limit = @min(max_configured, budget) };
    errdefer collector.discard();
    for (list.array.items) |item| {
        if (item != .string or !pathValid(item.string, "")) return kind.invalidPath();
        try collector.declared(dir, base, item.string);
    }
    return collector.files.toOwnedSlice(gpa);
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

test "declared resource directories are bounded, nonrecursive and deterministic" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const io = t.io;
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    try tmp.dir.createDirPath(io, "palette/archive");
    try tmp.dir.createDirPath(io, "notes/group");
    try tmp.dir.createDirPath(io, "skills/review/examples");
    try tmp.dir.createDirPath(io, "skills/unused");
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"themes\":[\"palette/b.json\",\"palette\"],\"prompts\":[\"notes\"],\"skills\":[\"skills\"]}" });
    for ([_][]const u8{
        "palette/b.json",         "palette/a.json",        "palette/archive/nested.json", "palette/bad.md",
        "notes/a.md",             "notes/group/hidden.md", "skills/review/SKILL.md",      "skills/review/examples/nested.md",
        "skills/unused/notes.md",
    }) |file| try tmp.dir.writeFile(io, .{ .sub_path = file, .data = file });
    if (comptime @import("builtin").os.tag != .windows)
        try tmp.dir.symLink(io, "b.json", "palette/link.json", .{});
    const themes = try load(t.allocator, io, root, .theme, 2);
    defer deinit(t.allocator, themes);
    try t.expectEqual(@as(usize, 2), themes.len);
    try t.expectEqualStrings("palette/b.json", themes[0].bytes);
    try t.expectEqualStrings("palette/a.json", themes[1].bytes);
    const prompts = try load(t.allocator, io, root, .prompt, 1);
    defer deinit(t.allocator, prompts);
    try t.expectEqual(@as(usize, 1), prompts.len);
    try t.expectEqualStrings("notes/a.md", prompts[0].bytes);
    const skills = try load(t.allocator, io, root, .skill, 1);
    defer deinit(t.allocator, skills);
    try t.expectEqual(@as(usize, 1), skills.len);
    try t.expectEqualStrings("skills/review/SKILL.md", skills[0].bytes);
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"themes\":[\"palette\"]}" });
    try t.expectError(error.InvalidConfiguredThemeList, load(t.allocator, io, root, .theme, 1));
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"themes\":[\"palette/bad.md\"]}" });
    try t.expectError(error.InvalidConfiguredThemePath, load(t.allocator, io, root, .theme, 4));
}

test "configured theme paths use exact JSON files and no patterns" {
    const t = std.testing;
    try t.expect(pathValid("theming/palette.json", ".json"));
    try t.expect(!pathValid("theming/palette.json", ".md"));
    try t.expect(!pathValid("theming/palette.md", ".json"));
    try t.expect(!pathValid("theming/*.json", ".json"));
}
