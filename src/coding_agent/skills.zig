//! Discover SKILL.md under skills directories.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const markdown = @import("markdown.zig");

pub const Skill = struct {
    name: []const u8,
    path: []const u8,
    content: []const u8,

    pub fn deinit(self: *Skill, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        gpa.free(self.path);
        gpa.free(self.content);
        self.* = undefined;
    }
};

/// Search:
/// - ~/.pi/agent/skills/<name>/SKILL.md
/// - <cwd>/.pi/skills/<name>/SKILL.md (when trust_project)
/// - <cwd>/.agents/skills/<name>/SKILL.md (when trust_project)
/// - package skills dirs passed in package_skill_dirs
pub fn discover(
    gpa: std.mem.Allocator,
    io: Io,
    cwd: []const u8,
    agent_dir: ?[]const u8,
    package_skill_dirs: []const []const u8,
) ![]Skill {
    return discoverTrusted(gpa, io, cwd, agent_dir, package_skill_dirs, true);
}

pub fn discoverTrusted(
    gpa: std.mem.Allocator,
    io: Io,
    cwd: []const u8,
    agent_dir: ?[]const u8,
    package_skill_dirs: []const []const u8,
    trust_project: bool,
) ![]Skill {
    var skills: std.ArrayList(Skill) = .empty;
    errdefer {
        for (skills.items) |*s| s.deinit(gpa);
        skills.deinit(gpa);
    }

    if (agent_dir) |ad| {
        const p = try std.fs.path.join(gpa, &.{ ad, "skills" });
        defer gpa.free(p);
        try scanSkillsDir(gpa, io, p, &skills);
    }

    if (trust_project) {
        {
            const p = try std.fs.path.join(gpa, &.{ cwd, ".pi", "skills" });
            defer gpa.free(p);
            try scanSkillsDir(gpa, io, p, &skills);
        }
        {
            const p = try std.fs.path.join(gpa, &.{ cwd, ".agents", "skills" });
            defer gpa.free(p);
            try scanSkillsDir(gpa, io, p, &skills);
        }
    }

    for (package_skill_dirs) |psd| {
        try scanSkillsDir(gpa, io, psd, &skills);
    }

    return try skills.toOwnedSlice(gpa);
}

pub fn loadFile(gpa: Allocator, io: Io, path: []const u8) !Skill {
    if (!std.mem.endsWith(u8, path, ".md")) return error.ExpectedMarkdown;
    const content = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(512 * 1024));
    errdefer gpa.free(content);
    if (!std.unicode.utf8ValidateSlice(content)) return error.InvalidSkillEncoding;
    const doc = markdown.parse(content);
    const parent = std.fs.path.dirname(path) orelse ".";
    const name = doc.name orelse if (std.mem.eql(u8, std.fs.path.basename(path), "SKILL.md")) std.fs.path.basename(parent) else std.fs.path.stem(path);
    if (name.len == 0 or name.len > 128 or std.mem.indexOfAny(u8, name, " \t\r\n/\\:") != null) return error.InvalidSkillName;
    const owned = try gpa.dupe(u8, name);
    errdefer gpa.free(owned);
    return .{ .name = owned, .path = try gpa.dupe(u8, path), .content = content };
}

pub fn scanSkillsDir(gpa: Allocator, io: Io, dir_path: []const u8, out: *std.ArrayList(Skill)) !void {
    var budget: usize = 16384;
    try scan(gpa, io, dir_path, out, 0, &budget);
}

fn scan(gpa: Allocator, io: Io, dir_path: []const u8, out: *std.ArrayList(Skill), depth: usize, budget: *usize) !void {
    if (depth > 12) return;
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.SymLinkLoop => return,
        else => return err,
    };
    defer dir.close(io);
    var it = dir.iterate();
    // A SKILL.md terminates discovery: its examples are not standalone skills.
    var dirs: std.ArrayList([]const u8) = .empty;
    defer {
        for (dirs.items) |d| gpa.free(d);
        dirs.deinit(gpa);
    }
    while (try it.next(io)) |entry| {
        if (budget.* == 0) return error.SkillDirectoryTooLarge;
        budget.* -= 1;
        if (entry.name[0] == '.' or std.mem.eql(u8, entry.name, "node_modules")) continue;
        if (entry.kind == .file and std.mem.eql(u8, entry.name, "SKILL.md")) {
            if (out.items.len >= 512) return error.TooManySkills;
            const file_path = try std.fs.path.join(gpa, &.{ dir_path, entry.name });
            defer gpa.free(file_path);
            var skill = try loadFile(gpa, io, file_path);
            errdefer skill.deinit(gpa);
            try out.append(gpa, skill);
            return;
        }
        if (entry.kind == .directory) {
            const child = try std.fs.path.join(gpa, &.{ dir_path, entry.name });
            errdefer gpa.free(child);
            try dirs.append(gpa, child);
        }
    }
    std.mem.sort([]const u8, dirs.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    for (dirs.items) |child| try scan(gpa, io, child, out, depth + 1, budget);
}

/// Takes ownership, including on allocation failure.
pub fn filterByNames(gpa: Allocator, skills: []Skill, allow: []const []const u8) ![]Skill {
    if (allow.len == 0) return skills;
    var count: usize = 0;
    for (skills) |*s| {
        for (allow) |name| {
            if (std.mem.eql(u8, name, s.name)) {
                skills[count] = s.*;
                count += 1;
                break;
            }
        } else s.deinit(gpa);
    }
    defer gpa.free(skills);
    errdefer for (skills[0..count]) |*skill| skill.deinit(gpa);
    return gpa.dupe(Skill, skills[0..count]);
}

pub fn summarize(gpa: Allocator, skills: []const Skill) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (skills) |s| {
        const doc = markdown.parse(s.content);
        if (doc.manual_only) continue;
        if (out.items.len == 0) try out.appendSlice(gpa, "# Available skills\nRead the corresponding SKILL.md only when applicable.\n");
        // Legacy native skills can lack front matter. Keep their names and
        // paths visible without promoting the first body line to metadata.
        if (!doc.has_description) {
            try out.print(gpa, "- **{s}** ({s})\n", .{ s.name, s.path });
            continue;
        }
        const description = try doc.describe(gpa, 1024);
        defer gpa.free(description);
        // Keep one catalog line per skill; a multiline description is not
        // another system message or a new section of the instructions.
        for (description) |*ch| if (ch.* < 0x20 or ch.* == 0x7f) {
            ch.* = ' ';
        };
        try out.print(gpa, "- **{s}**: {s} ({s})\n", .{ s.name, description, s.path });
    }
    return out.toOwnedSlice(gpa);
}

test "discover skills from temp dir" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..n];

    const skill_dir = try std.fs.path.join(gpa, &.{ root, ".pi", "skills", "demo" });
    defer gpa.free(skill_dir);
    try std.Io.Dir.cwd().createDirPath(io, skill_dir);
    const skill_file = try std.fs.path.join(gpa, &.{ skill_dir, "SKILL.md" });
    defer gpa.free(skill_file);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = skill_file, .data = "# Demo skill\nDoes demo things.\n" });

    const skills = try discover(gpa, io, root, null, &.{});
    defer {
        for (skills) |*s| {
            var mut = s.*;
            mut.deinit(gpa);
        }
        gpa.free(skills);
    }
    try std.testing.expectEqual(@as(usize, 1), skills.len);
    try std.testing.expectEqualStrings("demo", skills[0].name);

    const sum = try summarize(gpa, skills);
    defer gpa.free(sum);
    try std.testing.expect(std.mem.indexOf(u8, sum, "demo") != null);
    try std.testing.expect(std.mem.indexOf(u8, sum, "Demo skill") == null);
}
