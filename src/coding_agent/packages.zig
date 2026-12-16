//! Local-only package registry. Never execute package.json scripts, import
//! JavaScript or silently replace upstream's settings.json.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const max_bytes = 1024 * 1024;
const max_packages = 128;

pub const CommandHelp = struct { usage: []const u8, detail: []const u8 };

/// Special help is data only. It must neither open a package registry nor
/// run a command, even when a source or a project option is also present.
pub fn commandHelp(name: []const u8, args: []const []const u8) ?CommandHelp {
    var requested = false;
    for (args) |arg| {
        if (eq(arg, "--")) break;
        if (eq(arg, "--help") or eq(arg, "-h")) {
            requested = true;
            break;
        }
    }
    if (!requested) return null;
    if (eq(name, "install")) return .{
        .usage = "pi install <local-directory> [-l | --local]",
        .detail = "Register an existing local directory with native Markdown skills or prompts. Nothing is downloaded or run.",
    };
    if (eq(name, "list")) return .{
        .usage = "pi list [-l | --local]",
        .detail = "List registered local package paths without loading their resources.",
    };
    if (eq(name, "remove")) return .{
        .usage = "pi remove <name-or-path> [-l | --local]",
        .detail = "Remove only a registry entry. The registered directory and its files are not deleted.",
    };
    if (eq(name, "uninstall")) return .{
        .usage = "pi uninstall <name-or-path> [-l | --local]",
        .detail = "Alias for remove. It unregisters but never deletes the package directory.",
    };
    if (eq(name, "config")) return .{
        .usage = "pi config [-l | --local] [<registered-name> (--enable | --disable) (skills | prompts)]",
        .detail = "List or change one local package's resource category. No scripts, downloads, provider access or changes to settings.json.",
    };
    if (eq(name, "update")) return .{
        .usage = "pi update [name-or-path] [-l | --local]",
        .detail = "Revalidate registered local packages. This does not download, install, run scripts, or upgrade Pi.",
    };
    return null;
}

pub const Category = enum { skills, prompts };
pub const ConfigChange = struct { name: []const u8, category: Category, enabled: bool };
pub const ConfigOptions = struct { local: bool = false, change: ?ConfigChange = null };

pub fn configOptions(args: []const []const u8) !ConfigOptions {
    var out: ConfigOptions = .{};
    var name: ?[]const u8 = null;
    var change: ?struct { category: Category, enabled: bool } = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "--local") or eq(arg, "-l")) {
            if (out.local) return error.InvalidPackageArguments;
            out.local = true;
        } else if (eq(arg, "--enable") or eq(arg, "--disable")) {
            i += 1;
            if (i >= args.len or change != null) return error.InvalidPackageArguments;
            change = .{
                .category = std.meta.stringToEnum(Category, args[i]) orelse return error.InvalidPackageCategory,
                .enabled = eq(arg, "--enable"),
            };
        } else {
            if (name != null or std.mem.startsWith(u8, arg, "-")) return error.InvalidPackageArguments;
            try validate(arg);
            name = arg;
        }
    }
    if (change) |c| {
        out.change = .{ .name = name orelse return error.MissingPackageName, .category = c.category, .enabled = c.enabled };
    } else if (name != null) return error.InvalidPackageArguments;
    return out;
}

pub const Package = struct {
    name: []const u8,
    path: []const u8,
    skills_enabled: ?bool = null,
    prompts_enabled: ?bool = null,

    pub fn loads(self: Package, category: Category) bool {
        return switch (category) {
            .skills => self.skills_enabled orelse true,
            .prompts => self.prompts_enabled orelse true,
        };
    }

    pub fn deinit(self: *Package, gpa: Allocator) void {
        gpa.free(self.name);
        gpa.free(self.path);
        self.* = undefined;
    }
    fn clone(self: Package, gpa: Allocator) !Package {
        const name = try gpa.dupe(u8, self.name);
        errdefer gpa.free(name);
        return .{ .name = name, .path = try gpa.dupe(u8, self.path), .skills_enabled = self.skills_enabled, .prompts_enabled = self.prompts_enabled };
    }
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn validate(s: []const u8) !void {
    if (s.len == 0 or !std.unicode.utf8ValidateSlice(s)) return error.MalformedPackage;
    for (s) |ch| if (std.ascii.isControl(ch)) return error.MalformedPackage;
}

fn read(a: Allocator, io: Io, path: []const u8) !?[]const u8 {
    const dir = Io.Dir.cwd();
    const stat = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (stat.kind != .file) return error.ExpectedRegularFile;
    return try dir.readFileAlloc(io, path, a, .limited(max_bytes));
}

const Registry = struct {
    path: []const u8,
    original: ?[]const u8,
    items: std.ArrayList(Package) = .empty,

    fn load(a: Allocator, io: Io, agent_dir: []const u8) !Registry {
        const path = try std.fs.path.join(a, &.{ agent_dir, "packages.json" });
        const raw = try read(a, io, path);
        var registry = Registry{ .path = path, .original = raw };
        if (raw) |data| {
            const entries = try std.json.parseFromSliceLeaky([]const Package, a, data, .{});
            if (entries.len > max_packages) return error.TooManyPackages;
            for (entries) |pkg| {
                try validate(pkg.name);
                try validate(pkg.path);
                if (!std.fs.path.isAbsolute(pkg.path)) return error.ExpectedAbsolutePackagePath;
                if (std.mem.startsWith(u8, pkg.path, "\\\\") or std.mem.startsWith(u8, pkg.path, "//")) return error.NonLocalPackage;
                for (registry.items.items) |p| if (eq(pkg.name, p.name) or eq(pkg.path, p.path)) return error.DuplicatePackage;
                try registry.items.append(a, pkg);
            }
        }
        return registry;
    }

    fn save(self: Registry, a: Allocator, io: Io) !void {
        const bytes = try std.json.Stringify.valueAlloc(a, self.items.items, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
        if (bytes.len > max_bytes or self.items.items.len > max_packages) return error.TooManyPackages;
        var tmp = try Io.Dir.cwd().createFileAtomic(io, self.path, .{ .make_path = true, .replace = self.original != null, .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600) });
        defer tmp.deinit(io);
        try tmp.file.writePositionalAll(io, bytes, 0);
        try tmp.file.sync(io);
        if (self.original) |expected| {
            const current = try read(a, io, self.path) orelse return error.PackageRegistryChanged;
            if (!eq(current, expected)) return error.PackageRegistryChanged;
            try tmp.replace(io);
        } else try tmp.link(io);
    }
};

pub fn list(gpa: Allocator, io: Io, agent_dir: []const u8) ![]Package {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const registry = try Registry.load(scratch.allocator(), io, agent_dir);
    const result = try gpa.alloc(Package, registry.items.items.len);
    var copied: usize = 0;
    errdefer {
        for (result[0..copied]) |*p| p.deinit(gpa);
        gpa.free(result);
    }
    for (registry.items.items) |pkg| {
        result[copied] = try pkg.clone(gpa);
        copied += 1;
    }
    return result;
}

pub const Resource = struct { path: []const u8, file: bool };
pub const Manifest = struct {
    name: []const u8,
    prompts: []const Resource = &.{},
    skills: []const Resource = &.{},
};

/// Resolve existing, relative Markdown resources only. Refuse traversal, absolute
/// paths, URL schemes, symlink components and unsupported glob constructs.
fn resource(a: Allocator, io: Io, base: []const u8, spec: []const u8, skill: bool, optional: bool) !?Resource {
    try validate(spec);
    if (std.fs.path.isAbsolute(spec) or std.mem.indexOfAny(u8, spec, ":\\") != null) return error.UnsafeResourcePath;
    const glob = !skill and (eq(spec, "*.md") or std.mem.endsWith(u8, spec, "/*.md"));
    const relative = if (glob) spec[0 .. spec.len - 4] else spec;
    if (std.mem.indexOfAny(u8, relative, "*?[]!") != null) return error.UnsupportedResourcePattern;
    var parts = std.mem.tokenizeScalar(u8, relative, '/');
    var current = base;
    var kind: Io.File.Kind = .directory;
    while (parts.next()) |part| {
        if (eq(part, ".")) continue;
        if (eq(part, "..") or std.mem.endsWith(u8, part, " ") or std.mem.endsWith(u8, part, ".")) return error.UnsafeResourcePath;
        current = try std.fs.path.join(a, &.{ current, part });
        const stat = Io.Dir.cwd().statFile(io, current, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return if (optional) null else err,
            else => return err,
        };
        kind = stat.kind;
        if (kind != .directory and kind != .file) return error.UnsafeResourcePath;
    }
    if (kind == .file and (glob or !std.mem.endsWith(u8, current, ".md"))) return error.ExpectedMarkdown;
    return .{ .path = current, .file = kind == .file };
}

fn resources(a: Allocator, io: Io, base: []const u8, pi: ?Value, skill: bool) ![]const Resource {
    const key = if (skill) "skills" else "prompts";
    var found: std.ArrayList(Resource) = .empty;
    if (pi) |decl| {
        const paths = decl.object.get(key) orelse return &.{};
        if (paths != .array or paths.array.items.len > 128) return error.BadPackageManifest;
        for (paths.array.items) |item| {
            if (item != .string) return error.BadPackageManifest;
            if (try resource(a, io, base, item.string, skill, false)) |r| try found.append(a, r);
        }
    } else if (try resource(a, io, base, key, skill, true)) |r| try found.append(a, r);
    return found.items;
}

/// All returned strings are owned by the caller's scratch arena.
pub fn manifest(a: Allocator, io: Io, base: []const u8) !Manifest {
    return manifestFor(a, io, base, true, true);
}

pub fn manifestFor(a: Allocator, io: Io, base: []const u8, load_skills: bool, load_prompts: bool) !Manifest {
    if ((try Io.Dir.cwd().statFile(io, base, .{ .follow_symlinks = false })).kind != .directory) return error.PackageNotDirectory;
    var name = std.fs.path.basename(base);
    var pi: ?Value = null;
    if (try read(a, io, try std.fs.path.join(a, &.{ base, "package.json" }))) |raw| {
        const root = try std.json.parseFromSliceLeaky(Value, a, raw, .{});
        if (root != .object) return error.BadPackageManifest;
        if (root.object.get("name")) |n| {
            if (n != .string) return error.BadPackageManifest;
            name = n.string;
        }
        if (root.object.get("pi")) |item| {
            if (item != .object) return error.BadPackageManifest;
            pi = item;
        }
    }
    try validate(name);
    return .{
        .name = name,
        .prompts = if (load_prompts) try resources(a, io, base, pi, false) else &.{},
        .skills = if (load_skills) try resources(a, io, base, pi, true) else &.{},
    };
}

fn resolve(a: Allocator, io: Io, cwd: []const u8, source: []const u8) ![]const u8 {
    const path = if (std.mem.startsWith(u8, source, "path:")) source["path:".len..] else source;
    try validate(path);
    if (std.mem.startsWith(u8, path, "\\\\") or std.mem.startsWith(u8, path, "//")) return error.NonLocalPackage;
    if (std.mem.indexOfScalar(u8, path, ':')) |colon| if (!std.fs.path.isAbsolute(path) or colon != 1) return error.NonLocalPackage;
    const abs = try std.fs.path.resolve(a, &.{ cwd, path });
    var dir = try Io.Dir.cwd().openDir(io, abs, .{});
    defer dir.close(io);
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const length = try dir.realPath(io, &buf);
    return a.dupe(u8, buf[0..length]);
}

pub fn install(gpa: Allocator, io: Io, agent_dir: []const u8, source: []const u8, cwd: []const u8) !Package {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const path = try resolve(a, io, cwd, source);
    const info = try manifest(a, io, path);
    if (info.skills.len == 0 and info.prompts.len == 0) return error.NoNativePackageResources;
    const pkg = Package{ .name = info.name, .path = path };
    var registry = try Registry.load(a, io, agent_dir);
    for (registry.items.items) |p| {
        if (eq(p.path, path) and eq(p.name, pkg.name)) return p.clone(gpa);
        if (eq(p.name, pkg.name) or eq(p.path, path)) return error.DuplicatePackage;
    }
    var result = try pkg.clone(gpa);
    errdefer result.deinit(gpa);
    try registry.items.append(a, pkg);
    try registry.save(a, io);
    return result;
}

pub fn remove(gpa: Allocator, io: Io, agent_dir: []const u8, name: []const u8) !bool {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var registry = try Registry.load(a, io, agent_dir);
    for (registry.items.items, 0..) |p, i| {
        if (!eq(p.name, name) and !eq(p.path, name)) continue;
        _ = registry.items.orderedRemove(i);
        try registry.save(a, io);
        return true;
    }
    return false;
}

/// Change only an exact registered name and category. A disable needs
/// no package reads. Re-enable verifies only the opted-in local manifest
/// category; neither operation imports code or changes trust.
pub fn setCategory(gpa: Allocator, io: Io, agent_dir: []const u8, change: ConfigChange) !bool {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    try validate(change.name);
    var registry = try Registry.load(a, io, agent_dir);
    for (registry.items.items) |*pkg| {
        if (!eq(pkg.name, change.name)) continue;
        if (pkg.loads(change.category) == change.enabled) return false;
        if (change.enabled) {
            const info = try manifestFor(a, io, pkg.path, change.category == .skills, change.category == .prompts);
            if (!eq(info.name, pkg.name)) return error.PackageNameChanged;
            if ((if (change.category == .skills) info.skills else info.prompts).len == 0) return error.NoNativePackageResources;
        }
        switch (change.category) {
            .skills => pkg.skills_enabled = if (change.enabled) null else false,
            .prompts => pkg.prompts_enabled = if (change.enabled) null else false,
        }
        try registry.save(a, io);
        return true;
    }
    return error.PackageNotFound;
}

/// Local packages are referenced by path, so update only revalidates them.
pub fn verify(gpa: Allocator, io: Io, agent_dir: []const u8, name: ?[]const u8) !usize {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const registry = try Registry.load(a, io, agent_dir);
    var count: usize = 0;
    for (registry.items.items) |p| {
        if (name != null and !eq(name.?, p.name) and !eq(name.?, p.path)) continue;
        const info = try manifest(a, io, p.path);
        if (!eq(info.name, p.name)) return error.PackageNameChanged;
        if (info.skills.len == 0 and info.prompts.len == 0) return error.NoNativePackageResources;
        count += 1;
    }
    if (count == 0 and name != null) return error.PackageNotFound;
    return count;
}

/// Retained for existing native SDK callers using conventional skill folders.
pub fn packageSkillDirs(gpa: Allocator, packages: []const Package) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |path| gpa.free(path);
        out.deinit(gpa);
    }
    try out.ensureTotalCapacity(gpa, packages.len);
    for (packages) |pkg| if (pkg.loads(.skills)) out.appendAssumeCapacity(try std.fs.path.join(gpa, &.{ pkg.path, "skills" }));
    return out.toOwnedSlice(gpa);
}

test "package config parses only named category operations" {
    const t = std.testing;
    const list_scope = try configOptions(&.{"--local"});
    try t.expect(list_scope.local and list_scope.change == null);
    const change = try configOptions(&.{ "exact", "--disable", "prompts" });
    try t.expectEqualStrings("exact", change.change.?.name);
    try t.expect(change.change.?.category == .prompts and !change.change.?.enabled);
    try t.expectError(error.InvalidPackageCategory, configOptions(&.{ "exact", "--enable", "scripts" }));
    try t.expectError(error.MissingPackageName, configOptions(&.{ "--enable", "skills" }));
    try t.expectError(error.InvalidPackageArguments, configOptions(&.{ "exact", "--enable", "skills", "--disable", "skills" }));
    try t.expectError(error.InvalidPackageArguments, configOptions(&.{ "exact", "prefix" }));
}

test "install list remove package" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..n];

    const agent = try std.fs.path.join(gpa, &.{ root, "agent" });
    defer gpa.free(agent);
    try std.Io.Dir.cwd().createDirPath(io, agent);

    const pkg = try std.fs.path.join(gpa, &.{ root, "mypkg" });
    defer gpa.free(pkg);
    try std.Io.Dir.cwd().createDirPath(io, pkg);
    const skills = try std.fs.path.join(gpa, &.{ pkg, "skills" });
    defer gpa.free(skills);
    try std.Io.Dir.cwd().createDirPath(io, skills);

    var installed = try install(gpa, io, agent, "path:mypkg", root);
    defer installed.deinit(gpa);
    try std.testing.expectEqualStrings("mypkg", installed.name);

    const packages = try list(gpa, io, agent);
    defer {
        for (packages) |*p| {
            var mut = p.*;
            mut.deinit(gpa);
        }
        gpa.free(packages);
    }
    try std.testing.expectEqual(@as(usize, 1), packages.len);

    try std.testing.expect(try remove(gpa, io, agent, "mypkg"));
    const after = try list(gpa, io, agent);
    defer {
        for (after) |*p| {
            var mut = p.*;
            mut.deinit(gpa);
        }
        gpa.free(after);
    }
    try std.testing.expectEqual(@as(usize, 0), after.len);
}
