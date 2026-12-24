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
    return commandUsage(name);
}

/// This is also the syntax-error usage; it must stay independent of I/O.
pub fn commandUsage(name: []const u8) ?CommandHelp {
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
        .usage = "pi config [-l | --local] [<registered-name> (--resources [--category (skills | prompts)] | (--enable | --disable) (skills | prompts) [--resource <relative.md>])]",
        .detail = "List or change declared local Markdown files or change one package category. No scripts, downloads, provider access or changes to settings.json.",
    };
    if (eq(name, "update")) return .{
        .usage = "pi update [name-or-path] [-l | --local]",
        .detail = "Revalidate registered local packages. This does not download, install, run scripts, or upgrade Pi.",
    };
    return null;
}

pub const Category = enum { skills, prompts };
pub const ConfigChange = struct { name: []const u8, category: Category, enabled: bool, resource: ?[]const u8 = null };
pub const ConfigOptions = struct {
    local: bool = false,
    inspect: ?[]const u8 = null,
    change: ?ConfigChange = null,
    inspect_category: ?Category = null,
};

pub fn configOptions(args: []const []const u8) !ConfigOptions {
    var out: ConfigOptions = .{};
    var name: ?[]const u8 = null;
    var resource_path: ?[]const u8 = null;
    var inspect_resources = false;
    var inspect_category: ?Category = null;
    var change: ?struct { category: Category, enabled: bool } = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "--local") or eq(arg, "-l")) {
            if (out.local) return error.InvalidPackageArguments;
            out.local = true;
        } else if (eq(arg, "--resources")) {
            if (inspect_resources) return error.InvalidPackageArguments;
            inspect_resources = true;
        } else if (eq(arg, "--category")) {
            i += 1;
            if (i >= args.len or inspect_category != null) return error.InvalidPackageArguments;
            inspect_category = std.meta.stringToEnum(Category, args[i]) orelse return error.InvalidPackageCategory;
        } else if (eq(arg, "--resource")) {
            i += 1;
            if (i >= args.len or resource_path != null) return error.InvalidPackageArguments;
            resource_path = try configResourceKey(args[i]);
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
    if (inspect_resources) {
        if (change != null or resource_path != null) return error.InvalidPackageArguments;
        out.inspect = name orelse return error.MissingPackageName;
        out.inspect_category = inspect_category;
    } else if (inspect_category != null) {
        return error.InvalidPackageArguments;
    } else if (change) |c| {
        out.change = .{ .name = name orelse return error.MissingPackageName, .category = c.category, .enabled = c.enabled, .resource = resource_path };
    } else if (name != null or resource_path != null) return error.InvalidPackageArguments;
    return out;
}

pub const Package = struct {
    name: []const u8,
    path: []const u8,
    skills_enabled: ?bool = null,
    prompts_enabled: ?bool = null,
    excluded_skills: ?[]const []const u8 = null,
    excluded_prompts: ?[]const []const u8 = null,

    pub fn loads(self: Package, category: Category) bool {
        return switch (category) {
            .skills => self.skills_enabled orelse true,
            .prompts => self.prompts_enabled orelse true,
        };
    }

    fn exclusions(self: Package, category: Category) []const []const u8 {
        return switch (category) {
            .skills => self.excluded_skills orelse &.{},
            .prompts => self.excluded_prompts orelse &.{},
        };
    }

    pub fn includesFile(self: Package, category: Category, absolute: []const u8) bool {
        const excluded = self.exclusions(category);
        if (excluded.len == 0) return true;
        const relative = resourceRelative(self.path, absolute) orelse return false;
        return !isExcludedMember(excluded, relative);
    }

    /// Only prove absence from already admitted typed member requests. An
    /// untyped or unexpected request must still take the existing loader.
    pub fn mayContribute(self: Package, category: Category, selected: ?[]const []const u8) bool {
        const members = selected orelse return true;
        const limit: usize = if (category == .skills) max_skill_members else max_prompt_members;
        if (members.len > limit) return true;
        const excluded = self.exclusions(category);
        for (members) |entry| {
            const literal = literalMarkdownPath(entry) orelse return true;
            if (!isExcludedMember(excluded, literal)) return true;
        }
        return false;
    }

    pub fn deinit(self: *Package, gpa: Allocator) void {
        gpa.free(self.name);
        gpa.free(self.path);
        freeExclusions(gpa, self.excluded_skills);
        freeExclusions(gpa, self.excluded_prompts);
        self.* = undefined;
    }
    fn clone(self: Package, gpa: Allocator) !Package {
        const name = try gpa.dupe(u8, self.name);
        errdefer gpa.free(name);
        const path = try gpa.dupe(u8, self.path);
        errdefer gpa.free(path);
        const skill_files = try cloneExclusions(gpa, self.excluded_skills);
        errdefer freeExclusions(gpa, skill_files);
        return .{
            .name = name,
            .path = path,
            .skills_enabled = self.skills_enabled,
            .prompts_enabled = self.prompts_enabled,
            .excluded_skills = skill_files,
            .excluded_prompts = try cloneExclusions(gpa, self.excluded_prompts),
        };
    }
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn validate(s: []const u8) !void {
    if (s.len == 0 or !std.unicode.utf8ValidateSlice(s)) return error.MalformedPackage;
    for (s) |ch| if (std.ascii.isControl(ch)) return error.MalformedPackage;
}

const max_exclusions = 64;

fn freeExclusions(a: Allocator, names: ?[]const []const u8) void {
    if (names) |entries| {
        for (entries) |item| a.free(item);
        a.free(entries);
    }
}

fn cloneExclusions(a: Allocator, names: ?[]const []const u8) !?[]const []const u8 {
    const entries = names orelse return null;
    const owned = try a.alloc([]const u8, entries.len);
    var n: usize = 0;
    errdefer {
        for (owned[0..n]) |item| a.free(item);
        a.free(owned);
    }
    for (entries) |item| {
        owned[n] = try a.dupe(u8, item);
        n += 1;
    }
    return owned;
}

fn validateResourceKey(path: []const u8) !void {
    if (path.len > 256 or !std.mem.endsWith(u8, path, ".md")) return error.InvalidPackageResourcePath;
    for (path) |c| if (!std.ascii.isAlphanumeric(c) and c != '/' and c != '.' and c != '_' and c != '-' and c != ' ')
        return error.InvalidPackageResourcePath;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or eq(part, ".") or eq(part, "..") or part[0] == ' ' or part[part.len - 1] == ' ' or part[part.len - 1] == '.')
            return error.InvalidPackageResourcePath;
    }
}

// A single portable "./" marker is spelling only, never a path lookup.
fn configResourceKey(spelling: []const u8) ![]const u8 {
    const key = if (std.mem.startsWith(u8, spelling, "./")) spelling[2..] else spelling;
    try validateResourceKey(key);
    return key;
}

fn resourceSep(c: u8) bool {
    return c == '/' or (@import("builtin").os.tag == .windows and c == '\\');
}

fn sameResourcePath(left: []const u8, right: []const u8) bool {
    if (left.len != right.len) return false;
    for (left, right) |l, r| {
        const a: u8 = if (resourceSep(l)) '/' else l;
        const b: u8 = if (resourceSep(r)) '/' else r;
        if (@import("builtin").os.tag == .windows) {
            if (std.ascii.toLower(a) != std.ascii.toLower(b)) return false;
        } else if (a != b) return false;
    }
    return true;
}

fn isExcludedMember(excluded: []const []const u8, literal: []const u8) bool {
    for (excluded) |entry| {
        if (sameResourcePath(entry, literal)) return true;
    }
    return false;
}

fn resourceRelative(root: []const u8, absolute: []const u8) ?[]const u8 {
    var end = root.len;
    while (end != 0 and resourceSep(root[end - 1])) end -= 1;
    if (absolute.len <= end + 1 or !resourceSep(absolute[end]) or !sameResourcePath(root[0..end], absolute[0..end])) return null;
    return absolute[end + 1 ..];
}

fn validateExclusions(entries: []const []const u8) !void {
    if (entries.len > max_exclusions) return error.TooManyPackageExclusions;
    for (entries, 0..) |entry, i| {
        try validateResourceKey(entry);
        for (entries[0..i]) |previous| if (sameResourcePath(entry, previous)) return error.DuplicatePackageExclusion;
    }
}

fn read(a: Allocator, io: Io, path: []const u8) !?[]const u8 {
    return readAt(a, io, Io.Dir.cwd(), path);
}

fn readAt(a: Allocator, io: Io, dir: Io.Dir, path: []const u8) !?[]const u8 {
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
        return loadAt(a, io, Io.Dir.cwd(), path);
    }

    fn loadAt(a: Allocator, io: Io, dir: Io.Dir, path: []const u8) !Registry {
        const raw = try readAt(a, io, dir, path);
        var registry = Registry{ .path = path, .original = raw };
        if (raw) |data| {
            const entries = try std.json.parseFromSliceLeaky([]const Package, a, data, .{});
            if (entries.len > max_packages) return error.TooManyPackages;
            for (entries) |pkg| {
                try validate(pkg.name);
                try validate(pkg.path);
                try validateExclusions(pkg.exclusions(.skills));
                try validateExclusions(pkg.exclusions(.prompts));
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
        if (bytes.len >= max_bytes or self.items.items.len > max_packages) return error.TooManyPackages;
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
    return listRegistry(gpa, io, .{ .profile = agent_dir });
}

/// Use only the existing personal registry leaf under the admitted palette owner's settings directory.
pub fn listCapturedPaletteRegistry(gpa: Allocator, scope: *const @import("configured_files.zig").ScopeSettings) ![]Package {
    return listRegistry(gpa, scope.io, .{ .captured_palette_owner = scope.dir });
}

const RegistryListSource = union(enum) {
    profile: []const u8,
    captured_palette_owner: Io.Dir,
};

fn listRegistry(gpa: Allocator, io: Io, source: RegistryListSource) ![]Package {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const registry = switch (source) {
        .profile => |agent_dir| try Registry.load(a, io, agent_dir),
        .captured_palette_owner => |dir| try Registry.loadAt(a, io, dir, "packages.json"),
    };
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

pub const Resource = struct {
    path: []const u8,
    file: bool,
    // Only for a declared member in the new project policy's held root.
    held_member: ?[]const u8 = null,
};
pub const Manifest = struct {
    name: []const u8,
    prompts: []const Resource = &.{},
    skills: []const Resource = &.{},
};

const ParsedManifest = struct { root: Value, name: ?[]const u8, pi: ?Value };

fn decodeManifest(a: Allocator, raw: []const u8) !ParsedManifest {
    const root = try std.json.parseFromSliceLeaky(Value, a, raw, .{});
    if (root != .object) return error.BadPackageManifest;
    const name = if (root.object.get("name")) |n| blk: {
        if (n != .string) return error.BadPackageManifest;
        break :blk n.string;
    } else null;
    const pi = root.object.get("pi");
    if (pi) |item| if (item != .object) return error.BadPackageManifest;
    return .{ .root = root, .name = name, .pi = pi };
}

/// Counts declarations, not discovered files. Null means the section
/// was absent; zero means an explicitly empty declaration array.
pub const ResourceDeclarations = struct {
    extensions: ?usize = null,
    skills: ?usize = null,
    prompts: ?usize = null,
    themes: ?usize = null,
};

pub const ManifestSummary = struct {
    memory: std.heap.ArenaAllocator,
    name: ?[]const u8,
    version: ?[]const u8,
    explicit_pi: bool,
    declarations: ResourceDeclarations,
    scripts: usize,
    dependencies: usize,
    optional_dependencies: usize,
    peer_dependencies: usize,

    pub fn deinit(self: *ManifestSummary) void {
        self.memory.deinit();
        self.* = undefined;
    }
};

fn declarationCount(pi: ?Value, key: []const u8) !?usize {
    const object = pi orelse return null;
    const items = object.object.get(key) orelse return null;
    if (items != .array or items.array.items.len > 128) return error.BadPackageManifest;
    for (items.array.items) |item| {
        if (item != .string or item.string.len > 4096) return error.BadPackageManifest;
        validate(item.string) catch return error.BadPackageManifest;
    }
    return items.array.items.len;
}

fn stringMapCount(root: Value, key: []const u8) !usize {
    const items = root.object.get(key) orelse return 0;
    if (items != .object or items.object.count() > 256) return error.BadPackageManifest;
    var each = items.object.iterator();
    while (each.next()) |item| if (item.value_ptr.* != .string) return error.BadPackageManifest;
    return items.object.count();
}

fn manifestLabel(a: Allocator, value: ?[]const u8) !?[]const u8 {
    const text = value orelse return null;
    if (text.len > 256) return error.BadPackageManifest;
    validate(text) catch return error.BadPackageManifest;
    return try a.dupe(u8, text);
}

/// Inspect one explicit package.json byte slice without I/O. The owned
/// result never contains filter strings, locations, script commands or
/// dependency names/ranges. It discovers and grants nothing; even a valid
/// summary cannot certify installation or make an executable extension safe.
pub fn inspectManifest(gpa: Allocator, raw: []const u8) !ManifestSummary {
    if (raw.len > max_bytes) return error.PackageManifestTooLarge;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    try @import("../ai/wire.zig").checkJson(a, raw);
    const decoded = try decodeManifest(a, raw);
    const version = if (decoded.root.object.get("version")) |v| blk: {
        if (v != .string) return error.BadPackageManifest;
        break :blk v.string;
    } else null;
    const declarations: ResourceDeclarations = .{
        .extensions = try declarationCount(decoded.pi, "extensions"),
        .skills = try declarationCount(decoded.pi, "skills"),
        .prompts = try declarationCount(decoded.pi, "prompts"),
        .themes = try declarationCount(decoded.pi, "themes"),
    };
    const scripts = try stringMapCount(decoded.root, "scripts");
    const dependencies = try stringMapCount(decoded.root, "dependencies");
    const optional = try stringMapCount(decoded.root, "optionalDependencies");
    const peer = try stringMapCount(decoded.root, "peerDependencies");
    var memory = std.heap.ArenaAllocator.init(gpa);
    errdefer memory.deinit();
    const name = try manifestLabel(memory.allocator(), decoded.name);
    return .{
        .memory = memory,
        .name = name,
        .version = try manifestLabel(memory.allocator(), version),
        .explicit_pi = decoded.pi != null,
        .declarations = declarations,
        .scripts = scripts,
        .dependencies = dependencies,
        .optional_dependencies = optional,
        .peer_dependencies = peer,
    };
}

/// Pure declaration preflight; compatible means only that the current
/// native Markdown selector grammar can express this spelling. It does
/// not resolve anything or characterize a file's actual kind or safety.
pub const SelectorCounts = struct {
    compatible: usize = 0,
    unsupported_pattern: usize = 0,
    unsafe_spelling: usize = 0,
    malformed: usize = 0,
};

pub const SelectorReview = struct {
    explicit_pi: bool,
    skills: ?SelectorCounts,
    prompts: ?SelectorCounts,
};

const Selector = struct { relative: []const u8, markdown_glob: bool };

fn splitSelector(spec: []const u8, skill: bool) !Selector {
    try validate(spec);
    if (std.fs.path.isAbsolute(spec) or std.mem.indexOfAny(u8, spec, ":\\") != null) return error.UnsafeResourcePath;
    const glob = !skill and (eq(spec, "*.md") or std.mem.endsWith(u8, spec, "/*.md"));
    const relative = if (glob) spec[0 .. spec.len - 4] else spec;
    if (std.mem.indexOfAny(u8, relative, "*?[]!") != null) return error.UnsupportedResourcePattern;
    return .{ .relative = relative, .markdown_glob = glob };
}

fn checkSelectorSegment(part: []const u8) error{UnsafeResourcePath}!void {
    if (eq(part, ".") or part.len == 0) return;
    if (eq(part, "..") or std.mem.endsWith(u8, part, " ") or std.mem.endsWith(u8, part, ".")) return error.UnsafeResourcePath;
}

fn selectorClass(spec: []const u8, skill: bool) enum { compatible, unsupported_pattern, unsafe_spelling, malformed } {
    const selector = splitSelector(spec, skill) catch |reason| return switch (reason) {
        error.UnsupportedResourcePattern => .unsupported_pattern,
        error.UnsafeResourcePath => .unsafe_spelling,
        else => .malformed,
    };
    var parts = std.mem.tokenizeScalar(u8, selector.relative, '/');
    while (parts.next()) |part| checkSelectorSegment(part) catch return .unsafe_spelling;
    return .compatible;
}

fn selectorReviewFor(pi: ?Value, skill: bool) !?SelectorCounts {
    const value = pi orelse return null;
    const items = value.object.get(if (skill) "skills" else "prompts") orelse return null;
    if (items != .array or items.array.items.len > 128) return error.BadPackageManifest;
    var counts: SelectorCounts = .{};
    for (items.array.items) |item| {
        if (item != .string or item.string.len > 4096) {
            counts.malformed += 1;
            continue;
        }
        switch (selectorClass(item.string, skill)) {
            .compatible => counts.compatible += 1,
            .unsupported_pattern => counts.unsupported_pattern += 1,
            .unsafe_spelling => counts.unsafe_spelling += 1,
            .malformed => counts.malformed += 1,
        }
    }
    return counts;
}

/// Count declaration spellings from explicit manifest bytes. No paths or
/// source contents appear in the answer. This is not a resource loader,
/// installed-file check, trust/import decision or extension runtime.
pub fn inspectSelectors(gpa: Allocator, raw: []const u8) !SelectorReview {
    if (raw.len > max_bytes) return error.PackageManifestTooLarge;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    try @import("../ai/wire.zig").checkJson(a, raw);
    const parsed = try decodeManifest(a, raw);
    return .{
        .explicit_pi = parsed.pi != null,
        .skills = try selectorReviewFor(parsed.pi, true),
        .prompts = try selectorReviewFor(parsed.pi, false),
    };
}

/// The declaration shape only. Conventional directories and nonliteral
/// selectors need real discovery and are never inferred from this preview.
pub const FileSelectionMode = enum {
    conventional_default,
    omitted_category,
    explicit_empty,
    explicit_selectors,
};

pub const FileSelectorDiagnostics = struct {
    duplicate_literals: usize = 0,
    indeterminate: usize = 0,
    unsupported: usize = 0,
    unsafe: usize = 0,
    malformed: usize = 0,
};

pub const FileInventoryReview = struct {
    mode: FileSelectionMode,
    supplied_unique: usize,
    duplicate_supplied: usize,
    literal_hits: usize,
    literal_misses: usize,
    selectors: FileSelectorDiagnostics,
};

const max_inventory_files = 512;
const LiteralFiles = struct {
    mode: FileSelectionMode,
    names: std.StringHashMapUnmanaged(void) = .empty,
    diagnostics: FileSelectorDiagnostics = .{},
};

fn boundedManifest(a: Allocator, raw: []const u8) !ParsedManifest {
    if (raw.len > max_bytes) return error.PackageManifestTooLarge;
    try @import("../ai/wire.zig").checkJson(a, raw);
    return decodeManifest(a, raw);
}

fn literalFiles(a: Allocator, pi: ?Value, category: Category) !LiteralFiles {
    const object = pi orelse return .{ .mode = .conventional_default };
    const items = object.object.get(@tagName(category)) orelse return .{ .mode = .omitted_category };
    if (items != .array or items.array.items.len > 128) return error.BadPackageManifest;
    if (items.array.items.len == 0) return .{ .mode = .explicit_empty };
    var out: LiteralFiles = .{ .mode = .explicit_selectors };
    for (items.array.items) |item| {
        if (item != .string or item.string.len > 4096) {
            out.diagnostics.malformed += 1;
            continue;
        }
        switch (selectorClass(item.string, category == .skills)) {
            .compatible => {
                // Restrict the preview to the existing exact package resource
                // key syntax, not directory selectors, globs or aliases.
                validateResourceKey(item.string) catch {
                    out.diagnostics.indeterminate += 1;
                    continue;
                };
                const entry = try out.names.getOrPut(a, item.string);
                if (entry.found_existing) out.diagnostics.duplicate_literals += 1;
            },
            .unsupported_pattern => out.diagnostics.unsupported += 1,
            .unsafe_spelling => out.diagnostics.unsafe += 1,
            .malformed => out.diagnostics.malformed += 1,
        }
    }
    return out;
}

/// Compare exact, case-sensitive relative Markdown keys with a finite list
/// supplied by the caller. A miss means absent from that list, not from disk.
/// No filesystem, registry, extension, glob expansion or path output.
pub fn reviewFileInventory(gpa: Allocator, raw: []const u8, category: Category, supplied: []const []const u8) !FileInventoryReview {
    if (supplied.len > max_inventory_files) return error.PackageInventoryTooLarge;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const manifest_view = try boundedManifest(a, raw);
    var advertised: std.StringHashMapUnmanaged(void) = .empty;
    var duplicates: usize = 0;
    for (supplied) |key| {
        try validateResourceKey(key);
        const entry = try advertised.getOrPut(a, key);
        if (entry.found_existing) duplicates += 1;
    }
    const declared = try literalFiles(a, manifest_view.pi, category);
    var keys = declared.names.iterator();
    var hits: usize = 0;
    while (keys.next()) |entry| {
        if (advertised.contains(entry.key_ptr.*)) hits += 1;
    }
    return .{
        .mode = declared.mode,
        .supplied_unique = advertised.count(),
        .duplicate_supplied = duplicates,
        .literal_hits = hits,
        .literal_misses = declared.names.count() - hits,
        .selectors = declared.diagnostics,
    };
}

const FilterMetadata = @import("configured_files.zig").FilterMetadata;
const max_preview_rules = 128;
const max_preview_term_bytes = 387; // optional modifier, ./, then native maximum

/// Only selects a declaration field. The extension category is inert metadata.
pub const ResourceFilterCategory = enum {
    skills,
    prompts,
    themes,
    extensions,

    fn accepts(self: ResourceFilterCategory, path: []const u8) bool {
        return switch (self) {
            .skills, .prompts => FilterMetadata.validRelativeName(path, ".md"),
            .themes => FilterMetadata.validRelativeName(path, ".json"),
            .extensions => FilterMetadata.validRelativeName(path, ".ts") or
                FilterMetadata.validRelativeName(path, ".js"),
        };
    }
};

pub const ResourceFilterDiagnostics = struct {
    unresolved_terms: usize = 0,
    conflicting_exact: bool = false,

    fn resolved(self: ResourceFilterDiagnostics) bool {
        return self.unresolved_terms == 0 and !self.conflicting_exact;
    }
};

pub const ResourceFilterTally = struct {
    /// Caller-supplied names matched by at least one positive manifest term.
    manifest_matches: usize = 0,
    /// Matched names remaining after the manifest's own supported overrides.
    manifest_admitted: usize = 0,
    /// Admitted names remaining after the optional caller-supplied narrowing.
    selected: usize = 0,
};

pub const ResourceFilterPreview = struct {
    mode: FileSelectionMode,
    supplied_unique: usize,
    duplicate_supplied: usize,
    manifest_diagnostics: ResourceFilterDiagnostics,
    narrowing_diagnostics: ResourceFilterDiagnostics,
    /// Null for implicit/omitted discovery or any unresolved rule. Counts
    /// operate on the supplied inventory, not installed or loadable files.
    tally: ?ResourceFilterTally,
};

const FilterPlan = struct {
    positives: [max_preview_rules]FilterMetadata.Pattern = undefined,
    positive_count: usize = 0,
    overrides: [max_preview_rules]FilterMetadata.Decision = undefined,
    override_count: usize = 0,
    diagnostics: ResourceFilterDiagnostics = .{},

    fn relative(text: []const u8) []const u8 {
        // Accept Pi's explicit relative spelling before the unchanged
        // native lexical gate. The caller's inventory is already canonical.
        return if (std.mem.startsWith(u8, text, "./")) text[2..] else text;
    }

    fn offer(self: *FilterPlan, category: ResourceFilterCategory, raw: []const u8) void {
        if (!self.add(category, raw)) self.diagnostics.unresolved_terms += 1;
    }

    fn add(self: *FilterPlan, category: ResourceFilterCategory, raw: []const u8) bool {
        if (raw.len == 0 or raw.len > max_preview_term_bytes) return false;
        const kind = raw[0];
        switch (kind) {
            '!' => {
                const pattern = FilterMetadata.compile(relative(raw[1..])) orelse return false;
                self.overrides[self.override_count] = .{ .deny_pattern = pattern };
                self.override_count += 1;
            },
            '+', '-' => {
                const path = relative(raw[1..]);
                if (!category.accepts(path)) return false;
                for (self.overrides[0..self.override_count]) |entry| {
                    const opposite: ?[]const u8 = switch (entry) {
                        .allow_exact => |prior| if (kind == '-') prior else null,
                        .deny_exact => |prior| if (kind == '+') prior else null,
                        .deny_pattern => null,
                    };
                    if (opposite) |prior| {
                        // Native settings uses the last exact decision, but
                        // upstream package filters give forced exclusion
                        // precedence. Do not assert a cross-policy winner.
                        self.diagnostics.conflicting_exact = self.diagnostics.conflicting_exact or
                            FilterMetadata.sameRelativeName(prior, path);
                    }
                }
                self.overrides[self.override_count] = if (kind == '+') .{ .allow_exact = path } else .{ .deny_exact = path };
                self.override_count += 1;
            },
            else => {
                const value = relative(raw);
                if (std.mem.indexOfAny(u8, value, "*?") == null and !category.accepts(value)) return false;
                const pattern = FilterMetadata.compile(value) orelse return false;
                self.positives[self.positive_count] = pattern;
                self.positive_count += 1;
            },
        }
        return true;
    }

    fn matchesPositive(self: *const FilterPlan, key: []const u8) bool {
        for (self.positives[0..self.positive_count]) |filter| {
            if (FilterMetadata.matches(filter, key)) return true;
        }
        return false;
    }

    fn explicitlyRetained(self: *const FilterPlan, key: []const u8) bool {
        for (self.overrides[0..self.override_count]) |entry| switch (entry) {
            .allow_exact => |path| {
                if (FilterMetadata.sameRelativeName(path, key)) return true;
            },
            .deny_exact, .deny_pattern => {},
        };
        return false;
    }

    fn keeps(self: *const FilterPlan, key: []const u8) bool {
        return FilterMetadata.allowsExisting(self.overrides[0..self.override_count], key);
    }
};

/// Preview portable root-relative selectors over an inventory supplied by the
/// caller. No file kind, directory expansion, basename/parent lookup, install,
/// or executable loading is inferred. The matcher is the native finite
/// lexical subset; names follow its host casing rules. Unprefixed positives
/// declare a set; !, + and - modify it; + never adds an undeclared name.
/// Null narrowing keeps admitted names; an explicitly empty filter keeps none.
/// Safety and filesystem admission remain entirely with the existing loader.
pub fn previewResourceFilter(
    gpa: Allocator,
    raw_manifest: []const u8,
    category: ResourceFilterCategory,
    supplied: []const []const u8,
    narrowing: ?[]const []const u8,
) !ResourceFilterPreview {
    if (supplied.len > max_inventory_files) return error.PackageInventoryTooLarge;
    if (narrowing) |terms| {
        if (terms.len > max_preview_rules) return error.PackageFilterTooManyTerms;
    }
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const parsed_manifest = try boundedManifest(a, raw_manifest);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var inventory: std.ArrayList([]const u8) = .empty;
    for (supplied) |key| {
        if (!category.accepts(key)) return error.InvalidPackageResourcePath;
        const identity = if (comptime @import("builtin").os.tag == .windows) folded: {
            const lower = try a.dupe(u8, key);
            for (lower) |*byte| byte.* = std.ascii.toLower(byte.*);
            break :folded lower;
        } else key;
        if (!(try seen.getOrPut(a, identity)).found_existing) try inventory.append(a, key);
    }

    var mode: FileSelectionMode = .conventional_default;
    var declarations: FilterPlan = .{};
    if (parsed_manifest.pi) |pi| {
        mode = .omitted_category;
        if (pi.object.get(@tagName(category))) |entries| {
            if (entries != .array or entries.array.items.len > max_preview_rules) return error.BadPackageManifest;
            mode = if (entries.array.items.len == 0) .explicit_empty else .explicit_selectors;
            for (entries.array.items) |item| {
                if (item == .string) {
                    declarations.offer(category, item.string);
                } else declarations.diagnostics.unresolved_terms += 1;
            }
        }
    }
    var scope: FilterPlan = .{};
    if (narrowing) |terms| {
        for (terms) |term| scope.offer(category, term);
    }
    var report: ResourceFilterPreview = .{
        .mode = mode,
        .supplied_unique = inventory.items.len,
        .duplicate_supplied = supplied.len - inventory.items.len,
        .manifest_diagnostics = declarations.diagnostics,
        .narrowing_diagnostics = scope.diagnostics,
        .tally = null,
    };
    if (mode == .conventional_default or mode == .omitted_category or
        !report.manifest_diagnostics.resolved() or !report.narrowing_diagnostics.resolved()) return report;

    var tally: ResourceFilterTally = .{};
    for (inventory.items) |key| {
        if (!declarations.matchesPositive(key)) continue;
        tally.manifest_matches += 1;
        if (!declarations.keeps(key)) continue;
        tally.manifest_admitted += 1;
        if (narrowing) |terms| {
            if (terms.len == 0 or !scope.keeps(key)) continue;
            if (scope.positive_count != 0 and !scope.matchesPositive(key) and !scope.explicitlyRetained(key)) continue;
        }
        tally.selected += 1;
    }
    report.tally = tally;
    return report;
}

test "package filter preview narrows the declared caller inventory and counts four inert categories" {
    const t = std.testing;
    const fixture_manifest =
        \\{"name":"owned","pi":{
        \\ "prompts":["./notes/**/*.md","!notes/private/**","+notes/private/kept.md","-notes/drop.md"],
        \\ "skills":[],
        \\ "themes":["themes/*.json"],
        \\ "extensions":["extensions/*.ts","extensions/only.js"]
        \\}}
    ;
    const prompts = try previewResourceFilter(t.allocator, fixture_manifest, .prompts, &.{
        "notes/start.md", "notes/nested/real.md", "notes/private/kept.md", "notes/private/no.md",
        "notes/drop.md",  "foreign/inert.md",     "notes/start.md",
    }, &.{ "notes/*.md", "!notes/start.md", "+notes/private/kept.md", "+foreign/inert.md" });
    try t.expectEqualDeep(ResourceFilterPreview{
        .mode = .explicit_selectors,
        .supplied_unique = 6,
        .duplicate_supplied = 1,
        .manifest_diagnostics = .{},
        .narrowing_diagnostics = .{},
        .tally = ResourceFilterTally{ .manifest_matches = 5, .manifest_admitted = 3, .selected = 1 },
    }, prompts);

    const skills = try previewResourceFilter(t.allocator, fixture_manifest, .skills, &.{"skills/review/SKILL.md"}, &.{"+skills/review/SKILL.md"});
    try t.expectEqual(.explicit_empty, skills.mode);
    try t.expectEqualDeep(ResourceFilterTally{}, skills.tally.?);
    const only_override = try previewResourceFilter(t.allocator,
        \\{"pi":{"prompts":["+notes/start.md"]}}
    , .prompts, &.{"notes/start.md"}, null);
    try t.expectEqualDeep(ResourceFilterTally{}, only_override.tally.?);
    const themes = try previewResourceFilter(t.allocator, fixture_manifest, .themes, &.{ "themes/main.json", "themes/sub/alt.json" }, null);
    try t.expectEqualDeep(ResourceFilterTally{ .manifest_matches = 1, .manifest_admitted = 1, .selected = 1 }, themes.tally.?);
    const extensions = try previewResourceFilter(t.allocator, fixture_manifest, .extensions, &.{
        "extensions/source.ts", "extensions/only.js", "extensions/outside.js",
    }, &.{});
    try t.expectEqualDeep(ResourceFilterTally{ .manifest_matches = 2, .manifest_admitted = 2, .selected = 0 }, extensions.tally.?);
}

test "package filter preview distinguishes unresolved implicit and contradictory declarations" {
    const t = std.testing;
    const inventory: []const []const u8 = &.{"notes/source.md"};
    const conventional = try previewResourceFilter(t.allocator, "{\"name\":\"owned\"}", .prompts, inventory, null);
    try t.expectEqual(.conventional_default, conventional.mode);
    try t.expect(conventional.tally == null);

    const omitted = try previewResourceFilter(t.allocator, "{\"pi\":{\"skills\":[]}}", .prompts, inventory, null);
    try t.expectEqual(.omitted_category, omitted.mode);
    try t.expect(omitted.tally == null);

    const unknown = try previewResourceFilter(t.allocator,
        \\{"pi":{"prompts":["notes/*.md","../*.md","notes/*/child.md",4,"notes"]}}
    , .prompts, inventory, null);
    try t.expectEqual(@as(usize, 4), unknown.manifest_diagnostics.unresolved_terms);
    try t.expect(unknown.tally == null);

    const one = "{\"pi\":{\"prompts\":[\"notes/source.md\"]}}";
    const unresolved_scope = try previewResourceFilter(t.allocator, one, .prompts, inventory, &.{"!notes/*.{}"});
    try t.expectEqual(@as(usize, 1), unresolved_scope.narrowing_diagnostics.unresolved_terms);
    try t.expect(unresolved_scope.tally == null);
    for ([_][]const []const u8{
        &.{ "+notes/source.md", "-./notes/source.md" },
        &.{ "-notes/source.md", "+notes/source.md" },
    }) |terms| {
        const conflict = try previewResourceFilter(t.allocator, one, .prompts, inventory, terms);
        try t.expect(conflict.narrowing_diagnostics.conflicting_exact);
        try t.expect(conflict.tally == null);
    }
    const conflicting_manifest = try previewResourceFilter(t.allocator,
        \\{"pi":{"prompts":["notes/*.md","-notes/source.md","+notes/source.md"]}}
    , .prompts, inventory, null);
    try t.expect(conflicting_manifest.manifest_diagnostics.conflicting_exact);
    try t.expect(conflicting_manifest.tally == null);
}

test "package filter preview keeps its input extent and native name-casing limits" {
    const t = std.testing;
    const raw = "{\"pi\":{\"prompts\":[\"notes/*.md\"]}}";
    const too_many_files = [_][]const u8{"notes/here.md"} ** (max_inventory_files + 1);
    try t.expectError(error.PackageInventoryTooLarge, previewResourceFilter(t.allocator, raw, .prompts, &too_many_files, null));
    const too_many_terms = [_][]const u8{"!notes/here.md"} ** (max_preview_rules + 1);
    try t.expectError(error.PackageFilterTooManyTerms, previewResourceFilter(t.allocator, raw, .prompts, &.{}, &too_many_terms));
    const too_wide = [_]u8{'*'} ** (max_preview_term_bytes + 1);
    const oversized = try previewResourceFilter(t.allocator, raw, .prompts, &.{"notes/here.md"}, &.{&too_wide});
    try t.expectEqual(@as(usize, 1), oversized.narrowing_diagnostics.unresolved_terms);
    try t.expect(oversized.tally == null);
    for ([_][]const u8{ "../notes/here.md", "/notes/here.md", "notes\\here.md", "notes/con.md", "notes/.here.md", "notes/here.ts" }) |candidate| {
        try t.expectError(error.InvalidPackageResourcePath, previewResourceFilter(t.allocator, raw, .prompts, &.{candidate}, null));
    }
    const casing = try previewResourceFilter(t.allocator, raw, .prompts, &.{ "notes/here.md", "Notes/Here.md" }, null);
    const windows = @import("builtin").os.tag == .windows;
    try t.expectEqual(@as(usize, if (windows) 1 else 2), casing.supplied_unique);
    try t.expectEqual(@as(usize, if (windows) 1 else 0), casing.duplicate_supplied);
    try t.expectEqual(@as(usize, 1), casing.tally.?.selected);
}

pub const ManifestFieldChange = enum { absent, added, removed, unchanged, changed };

pub const FileSelectorDelta = struct {
    before_mode: FileSelectionMode,
    after_mode: FileSelectionMode,
    added_literals: usize,
    removed_literals: usize,
    before_selectors: FileSelectorDiagnostics,
    after_selectors: FileSelectorDiagnostics,
};

pub const ManifestChangeReview = struct {
    identity: ManifestFieldChange,
    version: ManifestFieldChange,
    skills: FileSelectorDelta,
    prompts: FileSelectorDelta,
    scripts_changed: bool,
    dependencies_changed: bool,
    extensions_changed: bool,
    themes_changed: bool,
};

fn fieldChange(before: ?[]const u8, after: ?[]const u8) ManifestFieldChange {
    const previous = before orelse return if (after == null) .absent else .added;
    const current = after orelse return .removed;
    return if (eq(previous, current)) .unchanged else .changed;
}

fn comparedVersion(a: Allocator, root: Value) !?[]const u8 {
    const value = root.object.get("version") orelse return null;
    if (value != .string) return error.BadPackageManifest;
    return manifestLabel(a, value.string);
}

fn countOnlyIn(left: LiteralFiles, right: LiteralFiles) usize {
    var keys = left.names.iterator();
    var count: usize = 0;
    while (keys.next()) |entry| {
        if (!right.names.contains(entry.key_ptr.*)) count += 1;
    }
    return count;
}

fn literalDelta(a: Allocator, before: ?Value, after: ?Value, category: Category) !FileSelectorDelta {
    const old = try literalFiles(a, before, category);
    const new = try literalFiles(a, after, category);
    return .{
        .before_mode = old.mode,
        .after_mode = new.mode,
        .added_literals = countOnlyIn(new, old),
        .removed_literals = countOnlyIn(old, new),
        .before_selectors = old.diagnostics,
        .after_selectors = new.diagnostics,
    };
}

fn stringMapChanged(before: Value, after: Value, key: []const u8) !bool {
    const old_count = try stringMapCount(before, key);
    const new_count = try stringMapCount(after, key);
    if (old_count != new_count) return true;
    if (old_count == 0) return false;
    const old = before.object.get(key).?.object;
    const new = after.object.get(key).?.object;
    var entries = old.iterator();
    while (entries.next()) |entry| {
        const item = new.get(entry.key_ptr.*) orelse return true;
        if (!eq(entry.value_ptr.string, item.string)) return true;
    }
    return false;
}

fn declarationChanged(before: ?Value, after: ?Value, key: []const u8) !bool {
    const old_count = try declarationCount(before, key);
    const new_count = try declarationCount(after, key);
    if (old_count != new_count) return true;
    if (old_count == null) return false;
    const old = before.?.object.get(key).?.array.items;
    const new = after.?.object.get(key).?.array.items;
    for (old, new) |prior, current| if (!eq(prior.string, current.string)) return true;
    return false;
}

/// Review two explicit manifests without applying anything. Maps ignore key
/// order; extension/theme declarations retain order. Only literal Markdown
/// selectors are set-compared. Unresolved selectors, version changes and
/// matching declarations say nothing about installed files or safe execution.
pub fn reviewManifestChange(gpa: Allocator, before: []const u8, after: []const u8) !ManifestChangeReview {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const old = try boundedManifest(a, before);
    const new = try boundedManifest(a, after);
    const dependency = try stringMapChanged(old.root, new.root, "dependencies");
    const optional = try stringMapChanged(old.root, new.root, "optionalDependencies");
    const peer = try stringMapChanged(old.root, new.root, "peerDependencies");
    return .{
        .identity = fieldChange(try manifestLabel(a, old.name), try manifestLabel(a, new.name)),
        .version = fieldChange(try comparedVersion(a, old.root), try comparedVersion(a, new.root)),
        .skills = try literalDelta(a, old.pi, new.pi, .skills),
        .prompts = try literalDelta(a, old.pi, new.pi, .prompts),
        .scripts_changed = try stringMapChanged(old.root, new.root, "scripts"),
        .dependencies_changed = dependency or optional or peer,
        .extensions_changed = try declarationChanged(old.pi, new.pi, "extensions"),
        .themes_changed = try declarationChanged(old.pi, new.pi, "themes"),
    };
}

pub const ManifestSnapshotOptions = struct {
    category: Category,
    supplied: []const []const u8 = &.{},
    /// Proposed manifest bytes only; not a second path or file.
    proposed: ?[]const u8 = null,
};

pub const ManifestSnapshot = struct {
    inventory: FileInventoryReview,
    proposed_change: ?ManifestChangeReview,
};

const manifest_leaf = "package.json";
const manifest_chunk = 32 * 1024;

fn checkManifestStat(metadata: Io.File.Stat, limit: usize) !void {
    if (metadata.kind != .file) return error.PackageManifestNotRegular;
    if (metadata.inode == 0 or metadata.nlink != 1) return error.PackageManifestUnstableIdentity;
    if (metadata.size > limit) return error.PackageManifestTooLarge;
}

fn sameManifestIdentity(expected: Io.File.Stat, actual: Io.File.Stat) bool {
    return actual.kind == .file and expected.inode == actual.inode and expected.nlink == actual.nlink and
        expected.size == actual.size and expected.mtime.toNanoseconds() == actual.mtime.toNanoseconds() and
        expected.ctime.toNanoseconds() == actual.ctime.toNanoseconds();
}

fn snapshotManifestBytes(gpa: Allocator, io: Io, directory: Io.Dir) ![]u8 {
    return snapshotPackageFile(gpa, io, directory, manifest_leaf, max_bytes);
}

fn snapshotPackageFile(gpa: Allocator, io: Io, directory: Io.Dir, leaf: []const u8, limit: usize) ![]u8 {
    const named_before = directory.statFile(io, leaf, .{ .follow_symlinks = false }) catch |reason| switch (reason) {
        error.IsDir, error.SymLinkLoop => return error.PackageManifestNotRegular,
        else => return reason,
    };
    try checkManifestStat(named_before, limit);
    const handle = directory.openFile(io, leaf, .{
        .mode = .read_only,
        .allow_directory = false,
        .follow_symlinks = false,
        .resolve_beneath = true,
    }) catch |reason| switch (reason) {
        error.FileNotFound, error.IsDir, error.SymLinkLoop => return error.PackageManifestChanged,
        else => return reason,
    };
    // Zig 0.16.0 Threaded opens no-follow files asynchronously on Windows
    // but reports a synchronous File flag. Match only that native backend
    // and keep the same handle, identity, and read policy.
    const target = @import("builtin");
    const file = if (comptime target.os.tag == .windows and std.mem.eql(u8, target.zig_version_string, "0.16.0")) native: {
        const threaded = Io.Threaded.global_single_threaded.io().vtable;
        if (io.vtable.dirOpenFile != threaded.dirOpenFile or io.vtable.fileReadPositional != threaded.fileReadPositional)
            break :native handle;
        var adjusted = handle;
        adjusted.flags.nonblocking = true;
        break :native adjusted;
    } else handle;
    defer file.close(io);
    if (!sameManifestIdentity(named_before, try file.stat(io))) return error.PackageManifestChanged;

    const bytes = try gpa.alloc(u8, @intCast(named_before.size));
    errdefer gpa.free(bytes);
    var offset: usize = 0;
    while (offset < bytes.len) {
        const part = bytes[offset..][0..@min(manifest_chunk, bytes.len - offset)];
        if (try file.readPositionalAll(io, part, @intCast(offset)) != part.len) return error.PackageManifestChanged;
        offset += part.len;
        if (!sameManifestIdentity(named_before, try file.stat(io))) return error.PackageManifestChanged;
    }
    var eof: [1]u8 = undefined;
    if (try file.readPositionalAll(io, &eof, named_before.size) != 0) return error.PackageManifestChanged;
    const named_after = directory.statFile(io, leaf, .{ .follow_symlinks = false }) catch |reason| switch (reason) {
        error.FileNotFound, error.IsDir, error.SymLinkLoop => return error.PackageManifestChanged,
        else => return reason,
    };
    if (!sameManifestIdentity(named_before, named_after) or
        !sameManifestIdentity(named_before, try file.stat(io))) return error.PackageManifestChanged;
    return bytes;
}

/// Snapshot the literal package.json inside a caller-owned directory handle.
/// The caller closes the directory. This opens no other leaf and never
/// lists, activates or installs anything. No file bytes or paths are returned.
/// Symlinks, hard links and unsupported identities fail closed; bounds apply
/// to bytes (plus one EOF probe), not an I/O deadline. This is not an atomic
/// filesystem snapshot or a sandbox for a hostile directory or I/O backend.
pub fn reviewManifestSnapshot(gpa: Allocator, io: Io, directory: Io.Dir, options: ManifestSnapshotOptions) !ManifestSnapshot {
    if (options.supplied.len > max_inventory_files) return error.PackageInventoryTooLarge;
    for (options.supplied) |key| try validateResourceKey(key);
    if (options.proposed) |bytes| if (bytes.len > max_bytes) return error.PackageManifestTooLarge;

    const bytes = try snapshotManifestBytes(gpa, io, directory);
    defer gpa.free(bytes);
    return .{
        .inventory = try reviewFileInventory(gpa, bytes, options.category, options.supplied),
        .proposed_change = if (options.proposed) |candidate| try reviewManifestChange(gpa, bytes, candidate) else null,
    };
}

pub const max_palette_declarations = 32;
const max_palette_size = 64 * 1024;

/// Read only literal palette leaves from a package already selected by the
/// local registration planner. An opted-out row is a whole-identity denial.
/// The returned JSON is arena-owned data, not an executable resource.
pub fn declaredPaletteFiles(a: Allocator, gpa: Allocator, io: Io, pkg: Package, remaining: usize) ![]const []const u8 {
    return declaredPaletteFilesFiltered(a, gpa, io, pkg, remaining, null);
}

/// Only names already admitted by the manifest can become palette reads.
pub fn declaredPaletteFilesFiltered(a: Allocator, gpa: Allocator, io: Io, pkg: Package, remaining: usize, allow: ?[]const []const u8) ![]const []const u8 {
    return declaredPaletteFilesForRegistered(a, gpa, io, pkg, remaining, allow, false);
}

/// The caller has already selected this registry identity and checked the
/// presence of all typed member policies. Only a completely untyped empty
/// pi object can opt into conventional flat palettes.
pub fn declaredPaletteFilesForRegistered(a: Allocator, gpa: Allocator, io: Io, pkg: Package, remaining: usize, allow: ?[]const []const u8, conventional_allowed: bool) ![]const []const u8 {
    if (!pkg.loads(.skills) and !pkg.loads(.prompts)) return &.{};
    if (allow) |members| {
        if (members.len == 0) return &.{};
        if (members.len > max_palette_declarations) return error.TooManyPackagePalettes;
        for (members) |name| _ = try literalPaletteMember(name);
    }
    const root = try openPaletteRoot(io, pkg.path);
    defer root.close(io);
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const work = scratch.allocator();
    const bytes = snapshotManifestBytes(work, io, root) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    const view = try decodeManifest(work, bytes);
    if (!eq(view.name orelse std.fs.path.basename(pkg.path), pkg.name)) return error.PackagePaletteIdentityChanged;
    if (conventional_allowed and allow == null) {
        if (view.pi) |pi| {
            if (pi.object.count() == 0) {
                const result = try conventionalRegisteredPalettes(a, work, io, root, remaining);
                try requirePaletteIdentity(io, root, pkg.path);
                return result;
            }
        }
    }
    const names = try declaredPaletteNames(work, view.pi, if (allow == null) remaining else max_palette_declarations);
    var selected: [max_palette_declarations][]const u8 = undefined;
    var n: usize = 0;
    for (names) |name| {
        if (allow) |members| {
            for (members) |member| {
                if (samePaletteMember(name, try literalPaletteMember(member))) break;
            } else continue;
        }
        selected[n] = name;
        n += 1;
    }
    if (n > remaining) return error.TooManyPackagePalettes;
    const result = try a.alloc([]const u8, n);
    for (selected[0..n], result) |name, *json| json.* = try readPaletteLeaf(a, io, root, name);
    try requirePaletteIdentity(io, root, pkg.path);
    return result;
}

fn conventionalRegisteredPalettes(a: Allocator, scratch: Allocator, io: Io, root: Io.Dir, remaining: usize) ![]const []const u8 {
    const info = root.statFile(io, "themes", .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    if (info.kind != .directory) return &.{};
    const dir = try root.openDir(io, "themes", .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io);

    var names: [max_palette_declarations][]const u8 = undefined;
    var n: usize = 0;
    var over_limit = false;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        // Pi reads these rules in the conventional scan root. Until their
        // grammar is supported here, presence alone withholds this fallback.
        for ([_][]const u8{ ".gitignore", ".ignore", ".fdignore" }) |name| {
            const matches = if (@import("builtin").os.tag == .windows)
                std.ascii.eqlIgnoreCase(entry.name, name)
            else
                eq(entry.name, name);
            if (matches) return &.{};
        }
        if (entry.kind != .file or entry.name.len == 0 or entry.name[0] == '.' or
            !std.mem.endsWith(u8, entry.name, ".json")) continue;
        if (n == @min(remaining, max_palette_declarations)) {
            // Keep examining names for an unsupported ignore policy, without
            // allocating another candidate or reading any palette body.
            over_limit = true;
            continue;
        }
        names[n] = try scratch.dupe(u8, entry.name);
        n += 1;
    }
    if (over_limit) return error.TooManyPackagePalettes;
    std.mem.sortUnstable([]const u8, names[0..n], {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    for (names[0..n], 0..) |name, i| {
        const literal = try literalPaletteMember(name);
        if (!eq(literal, name)) return error.InvalidPackagePalettePath;
        for (names[0..i]) |old| if (samePaletteMember(old, name)) return error.DuplicatePackagePalettePath;
    }
    const result = try a.alloc([]const u8, n);
    for (names[0..n], result) |name, *json| json.* = try readPaletteLeaf(a, io, dir, name);
    return result;
}

pub fn literalPaletteMember(raw: []const u8) ![]const u8 {
    const name = if (std.mem.startsWith(u8, raw, "./")) raw[2..] else raw;
    if (!FilterMetadata.validRelativeName(name, ".json")) return error.InvalidPackagePalettePath;
    return name;
}

pub fn samePaletteMember(left: []const u8, right: []const u8) bool {
    return FilterMetadata.sameRelativeName(left, right);
}

fn declaredPaletteNames(a: Allocator, pi: ?Value, remaining: usize) ![]const []const u8 {
    const declaration = pi orelse return &.{};
    const field = declaration.object.get("themes") orelse return &.{};
    if (field != .array) return error.BadPackageManifest;
    if (field.array.items.len > @min(max_palette_declarations, remaining)) return error.TooManyPackagePalettes;
    const paths = try a.alloc([]const u8, field.array.items.len);
    for (field.array.items, 0..) |entry, i| {
        if (entry != .string) return error.BadPackageManifest;
        const name = try literalPaletteMember(entry.string);
        for (paths[0..i]) |old| if (samePaletteMember(old, name)) return error.DuplicatePackagePalettePath;
        paths[i] = name;
    }
    return paths;
}

/// Validate the stored canonical spelling before opening even its first hop.
/// Drive-relative/UNC, namespace aliases and traversals cannot name a base.
fn paletteRootPrefix(path: []const u8) !usize {
    if (path.len > Io.Dir.max_path_bytes or !std.unicode.utf8ValidateSlice(path) or !std.fs.path.isAbsolute(path))
        return error.InvalidPackagePaletteRoot;
    const windows = @import("builtin").os.tag == .windows;
    const prefix: usize = if (windows) 3 else 1;
    if (path.len <= prefix or (windows and (!std.ascii.isAlphabetic(path[0]) or path[1] != ':' or !resourceSep(path[2]))))
        return error.InvalidPackagePaletteRoot;
    var parts = std.mem.splitAny(u8, path[prefix..], if (windows) "/\\" else "/");
    var count: usize = 0;
    while (parts.next()) |part| {
        count += 1;
        if (count > 64 or part.len == 0 or eq(part, ".") or eq(part, "..")) return error.InvalidPackagePaletteRoot;
        if (part[0] == ' ' or part[part.len - 1] == ' ' or part[part.len - 1] == '.') return error.InvalidPackagePaletteRoot;
        for (part) |c| if (c < 32 or c == 127 or std.mem.indexOfScalar(u8, "\\:*?\"<>|", c) != null)
            return error.InvalidPackagePaletteRoot;
        if (windows) {
            const stem = part[0 .. std.mem.indexOfScalar(u8, part, '.') orelse part.len];
            for ([_][]const u8{ "con", "prn", "aux", "nul", "conin$", "conout$" }) |device|
                if (std.ascii.eqlIgnoreCase(stem, device)) return error.InvalidPackagePaletteRoot;
            if (stem.len == 4 and (std.ascii.eqlIgnoreCase(stem[0..3], "com") or
                std.ascii.eqlIgnoreCase(stem[0..3], "lpt")) and std.ascii.isDigit(stem[3])) return error.InvalidPackagePaletteRoot;
        }
    }
    return prefix;
}

/// A syntax gate for comparison with an existing registry identity, not a
/// canonicalizer or a grant to open a setting's value.
pub fn isLiteralLocalRegistryIdentity(path: []const u8) bool {
    _ = paletteRootPrefix(path) catch return false;
    return true;
}

fn requirePaletteIdentity(io: Io, root: Io.Dir, expected: []const u8) !void {
    var canonical: [Io.Dir.max_path_bytes]u8 = undefined;
    const used = try root.realPath(io, &canonical);
    if (!eq(expected, canonical[0..used])) return error.PackagePaletteIdentityChanged;
}

fn openPaletteRoot(io: Io, canonical: []const u8) !Io.Dir {
    const prefix = try paletteRootPrefix(canonical);
    var opened = try Io.Dir.cwd().openDir(io, canonical[0..prefix], .{ .follow_symlinks = false });
    errdefer opened.close(io);
    var parts = std.mem.splitAny(u8, canonical[prefix..], if (@import("builtin").os.tag == .windows) "/\\" else "/");
    while (parts.next()) |part| {
        if ((try opened.statFile(io, part, .{ .follow_symlinks = false })).kind != .directory)
            return error.InvalidPackagePaletteRoot;
        const child = try opened.openDir(io, part, .{ .follow_symlinks = false });
        opened.close(io);
        opened = child;
    }
    try requirePaletteIdentity(io, opened, canonical);
    return opened;
}

fn readPaletteLeaf(a: Allocator, io: Io, root: Io.Dir, name: []const u8) ![]const u8 {
    var dir = root;
    var own = false;
    defer if (own) dir.close(io);
    var rest = name;
    while (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
        const segment = rest[0..slash];
        if ((try dir.statFile(io, segment, .{ .follow_symlinks = false })).kind != .directory)
            return error.InvalidPackagePalettePath;
        const next = try dir.openDir(io, segment, .{ .follow_symlinks = false });
        if (own) dir.close(io);
        dir = next;
        own = true;
        rest = rest[slash + 1 ..];
    }
    return snapshotPackageFile(a, io, dir, rest, max_palette_size) catch |err| return switch (err) {
        error.PackageManifestNotRegular => error.PackagePaletteNotRegular,
        error.PackageManifestUnstableIdentity => error.PackagePaletteUnstableIdentity,
        error.PackageManifestTooLarge => error.PackagePaletteTooLarge,
        error.PackageManifestChanged => error.PackagePaletteChanged,
        else => err,
    };
}

/// Resolve existing, relative Markdown resources only. Refuse traversal, absolute
/// paths, URL schemes, symlink components and unsupported glob constructs.
fn resource(a: Allocator, io: Io, base: []const u8, spec: []const u8, skill: bool, optional: bool) !?Resource {
    const selector = try splitSelector(spec, skill);
    const glob = selector.markdown_glob;
    var parts = std.mem.tokenizeScalar(u8, selector.relative, '/');
    var current = base;
    var kind: Io.File.Kind = .directory;
    while (parts.next()) |part| {
        if (eq(part, ".")) continue;
        try checkSelectorSegment(part);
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

pub const max_prompt_members = 32;
pub const max_skill_members = 32;

fn literalMarkdownPath(raw: []const u8) ?[]const u8 {
    const name = if (std.mem.startsWith(u8, raw, "./")) raw[2..] else raw;
    return if (FilterMetadata.validRelativeName(name, ".md")) name else null;
}

pub fn literalPromptMember(raw: []const u8) ![]const u8 {
    return literalMarkdownPath(raw) orelse return error.InvalidPackagePromptPath;
}

pub fn literalSkillMember(raw: []const u8) ![]const u8 {
    return literalMarkdownPath(raw) orelse return error.InvalidPackageSkillPath;
}

fn matchMemberDeclaration(spec: []const u8, skill: bool, allow: []const []const u8, excluded: []const []const u8, denied: []const []const u8) !?[]const u8 {
    const selector = try splitSelector(spec, skill);
    var parts = std.mem.tokenizeScalar(u8, selector.relative, '/');
    while (parts.next()) |part| try checkSelectorSegment(part);
    if (selector.markdown_glob) return null;
    const name = literalMarkdownPath(selector.relative) orelse return null;
    // Use the existing registry member identity, not the settings spelling,
    // so explicitly selecting an excluded member can't cause even a stat.
    if (isExcludedMember(excluded, name)) return null;
    // The project delta is an exact subtraction, not a registry exclusion
    // or a case/separator alias. It cannot match outside the typed lane.
    for (denied) |path| if (eq(path, name)) return null;
    for (allow) |entry| {
        if (eq(name, literalMarkdownPath(entry) orelse continue)) return name;
    }
    return null;
}

fn resources(a: Allocator, io: Io, base: []const u8, pi: ?Value, skill: bool, members: ?[]const []const u8, excluded: []const []const u8, denied: []const []const u8, hold_members: bool) ![]const Resource {
    const key = if (skill) "skills" else "prompts";
    var found: std.ArrayList(Resource) = .empty;
    var matched: [@max(max_skill_members, max_prompt_members)][]const u8 = undefined;
    var matched_count: usize = 0;
    if (pi) |decl| {
        const paths = decl.object.get(key) orelse return &.{};
        if (paths != .array or paths.array.items.len > 128) return error.BadPackageManifest;
        declarations: for (paths.array.items) |item| {
            if (item != .string) return error.BadPackageManifest;
            if (members) |allow| {
                const member = (try matchMemberDeclaration(item.string, skill, allow, excluded, denied)) orelse continue;
                // Match only the exact literal already admitted by the
                // typed policy. Repeats keep the first declaration's place.
                for (matched[0..matched_count]) |prior| {
                    if (eq(member, prior)) continue :declarations;
                }
                if (matched_count == matched.len)
                    return if (skill) error.InvalidPackageSkillFilter else error.InvalidPackagePromptFilter;
                matched[matched_count] = member;
                matched_count += 1;
                if (hold_members) {
                    // The absolute spelling is only a display identity.
                    // Stat/open will occur beneath the held package root.
                    try found.append(a, .{
                        .path = try std.fs.path.join(a, &.{ base, member }),
                        .file = true,
                        .held_member = member,
                    });
                    continue;
                }
            }
            if (try resource(a, io, base, item.string, skill, false)) |r| {
                // Even an exact ".md" declaration may be a directory.
                if (members == null or r.file) try found.append(a, r);
            }
        }
    } else if (members == null) {
        if (try resource(a, io, base, key, skill, true)) |r| try found.append(a, r);
    }
    return found.items;
}

/// All returned strings are owned by the caller's scratch arena.
pub fn manifest(a: Allocator, io: Io, base: []const u8) !Manifest {
    return manifestFor(a, io, base, true, true);
}

pub const MemberDenials = struct {
    skills: []const []const u8 = &.{},
    prompts: []const []const u8 = &.{},
};

pub const MemberFilters = struct {
    skills: ?[]const []const u8 = null,
    prompts: ?[]const []const u8 = null,
    denied: MemberDenials = .{},
    palette_filter_present: bool = false,
};

pub fn manifestFor(a: Allocator, io: Io, base: []const u8, load_skills: bool, load_prompts: bool) !Manifest {
    return manifestWithMembers(a, io, base, null, load_skills, load_prompts, .{}, &.{}, &.{}, null, null);
}

fn manifestForRegisteredConfig(a: Allocator, io: Io, pkg: Package, load_skills: bool, load_prompts: bool) !Manifest {
    return manifestWithMembers(a, io, pkg.path, pkg.name, load_skills, load_prompts, .{}, &.{}, &.{}, null, null);
}

pub fn manifestForMembers(a: Allocator, io: Io, pkg: Package, load_skills: bool, load_prompts: bool, filters: MemberFilters) !Manifest {
    const has_typed_members = (load_skills and filters.skills != null) or
        (load_prompts and filters.prompts != null);
    const fallback_skills = load_skills and pkg.loads(.skills);
    const fallback_prompts = load_prompts and pkg.loads(.prompts);
    const empty_pi: ?EmptyPiFallback = if ((fallback_skills or fallback_prompts) and
        filters.skills == null and filters.prompts == null and !filters.palette_filter_present and
        filters.denied.skills.len == 0 and filters.denied.prompts.len == 0)
        .{ .name = pkg.name, .skills = fallback_skills, .prompts = fallback_prompts }
    else
        null;
    return manifestWithMembers(a, io, pkg.path, if (has_typed_members) pkg.name else null, load_skills, load_prompts, filters, pkg.exclusions(.skills), pkg.exclusions(.prompts), null, empty_pi);
}

pub fn openProjectMarkdownRoot(io: Io, pkg: Package) !Io.Dir {
    // Reuse the canonical registered-root guard, not a settings path.
    return openPaletteRoot(io, pkg.path) catch |err| return switch (err) {
        error.InvalidPackagePaletteRoot => error.UnsafeResourcePath,
        error.PackagePaletteIdentityChanged => error.PackageMarkdownIdentityChanged,
        else => err,
    };
}

pub fn verifyProjectMarkdownRoot(io: Io, root: Io.Dir, pkg: Package) !void {
    requirePaletteIdentity(io, root, pkg.path) catch |err| return switch (err) {
        error.PackagePaletteIdentityChanged => error.PackageMarkdownIdentityChanged,
        else => err,
    };
}

/// Walk only the matched declaration's parents, relative to the held
/// registration. Null means the caller retains its original root handle.
pub fn openProjectMarkdownParent(io: Io, root: Io.Dir, member: []const u8) !?Io.Dir {
    if (!FilterMetadata.validRelativeName(member, ".md")) return error.UnsafeResourcePath;
    var owned: ?Io.Dir = null;
    errdefer if (owned) |directory| directory.close(io);
    var rest = member;
    while (std.mem.indexOfScalar(u8, rest, '/')) |separator| {
        const parent = owned orelse root;
        const component = rest[0..separator];
        const before = try parent.statFile(io, component, .{ .follow_symlinks = false });
        if (before.kind != .directory) return error.UnsafeResourcePath;
        const next = try parent.openDir(io, component, .{ .follow_symlinks = false });
        const after = next.stat(io) catch |err| {
            next.close(io);
            return err;
        };
        if (after.kind != .directory or after.inode != before.inode) {
            next.close(io);
            return error.PackageMarkdownIdentityChanged;
        }
        if (owned) |directory| directory.close(io);
        owned = next;
        rest = rest[separator + 1 ..];
    }
    return owned;
}

pub fn manifestForHeldProjectMembers(a: Allocator, io: Io, root: Io.Dir, pkg: Package, load_skills: bool, load_prompts: bool, filters: MemberFilters) !Manifest {
    return manifestWithMembers(a, io, pkg.path, pkg.name, load_skills, load_prompts, filters, pkg.exclusions(.skills), pkg.exclusions(.prompts), root, null);
}

fn validateTypedDenials(denied: []const []const u8, typed: bool, comptime skill: bool) !void {
    if (denied.len == 0) return;
    if (!typed) return error.ProjectPackageDeltaRequiresTypedMembers;
    const max = if (skill) max_skill_members else max_prompt_members;
    const invalid = if (skill) error.InvalidPackageSkillFilter else error.InvalidPackagePromptFilter;
    if (denied.len > max) return invalid;
    for (denied) |name| {
        const literal = if (skill) try literalSkillMember(name) else try literalPromptMember(name);
        if (!eq(literal, name)) return invalid;
    }
}

const EmptyPiFallback = struct { name: []const u8, skills: bool, prompts: bool };

fn manifestWithMembers(a: Allocator, io: Io, base: []const u8, registered_name: ?[]const u8, load_skills: bool, load_prompts: bool, filters: MemberFilters, excluded_skills: []const []const u8, excluded_prompts: []const []const u8, held_root: ?Io.Dir, empty_pi: ?EmptyPiFallback) !Manifest {
    const prompt_members = if (load_prompts) filters.prompts else null;
    if (prompt_members) |allow| {
        if (allow.len == 0) return error.EmptyPackagePromptFilter;
        if (allow.len > max_prompt_members) return error.InvalidPackagePromptFilter;
        for (allow) |name| _ = try literalPromptMember(name);
    }
    const skill_members = if (load_skills) filters.skills else null;
    if (skill_members) |allow| {
        if (allow.len == 0) return error.EmptyPackageSkillFilter;
        if (allow.len > max_skill_members) return error.InvalidPackageSkillFilter;
        for (allow) |name| _ = try literalSkillMember(name);
    }
    // Keep the original load flags and declared-shape checks. Do not turn
    // an excluded typed category into an untyped scan or an early empty list.
    if (load_prompts) try validateTypedDenials(filters.denied.prompts, prompt_members != null, false);
    if (load_skills) try validateTypedDenials(filters.denied.skills, skill_members != null, true);
    if (held_root == null and (try Io.Dir.cwd().statFile(io, base, .{ .follow_symlinks = false })).kind != .directory)
        return error.PackageNotDirectory;
    var name = std.fs.path.basename(base);
    var pi: ?Value = null;
    const manifest_bytes = if (held_root) |root|
        @import("configured_files.zig").readOrdinaryChild(a, io, root, "package.json", max_bytes, false) catch |err| switch (err) {
            error.ConfiguredResourceMissing => null,
            else => return err,
        }
    else
        try read(a, io, try std.fs.path.join(a, &.{ base, "package.json" }));
    if (manifest_bytes) |raw| {
        const decoded = try decodeManifest(a, raw);
        name = decoded.name orelse name;
        pi = decoded.pi;
    }
    try validate(name);
    // Bind the caller's existing registry identity before probing any declarations.
    if (registered_name) |expected| {
        if (!eq(name, expected)) return error.PackageNameChanged;
    }
    var skill_pi = pi;
    var prompt_pi = pi;
    if (empty_pi) |fallback| {
        if (pi) |decl| {
            // An empty object has no declarations. Verify the registered
            // identity before taking either enabled conventional route.
            if (decl.object.count() == 0) {
                if (!eq(name, fallback.name)) return error.PackageNameChanged;
                if (fallback.skills) skill_pi = null;
                if (fallback.prompts) prompt_pi = null;
            }
        }
    }
    return .{
        .name = name,
        .prompts = if (load_prompts) try resources(a, io, base, prompt_pi, false, prompt_members, excluded_prompts, filters.denied.prompts, held_root != null) else &.{},
        .skills = if (load_skills) try resources(a, io, base, skill_pi, true, skill_members, excluded_skills, filters.denied.skills, held_root != null) else &.{},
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

/// The registry has unique names and paths separately. An exact selector
/// can still match a name in one row and the stored path of another.
fn uniqueRegistrySelector(rows: []const Package, selector: []const u8) !?usize {
    var found: ?usize = null;
    for (rows, 0..) |row, i| {
        if (!eq(row.name, selector) and !eq(row.path, selector)) continue;
        // A row matching both fields is visited only once.
        if (found != null) return error.AmbiguousPackageSelector;
        found = i;
    }
    return found;
}

pub fn remove(gpa: Allocator, io: Io, agent_dir: []const u8, name: []const u8) !bool {
    return removeRegistered(gpa, io, agent_dir, name, null);
}

pub fn removeFromCwd(gpa: Allocator, io: Io, agent_dir: []const u8, cwd: []const u8, selector: []const u8) !bool {
    return removeRegistered(gpa, io, agent_dir, selector, cwd);
}

fn removeRegistered(gpa: Allocator, io: Io, agent_dir: []const u8, name: []const u8, cwd: ?[]const u8) !bool {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var registry = try Registry.load(a, io, agent_dir);
    const rows = registry.items.items;
    const index = if (try uniqueRegistrySelector(rows, name)) |exact_index|
        exact_index
    else
        (try directRegistrySelectorWithNested(rows, cwd, name, true)) orelse return false;
    _ = registry.items.orderedRemove(index);
    try registry.save(a, io);
    return true;
}

pub const ListedResource = struct { category: Category, path: []const u8, enabled: bool };

/// Inspect both enabled categories without opening selected Markdown bodies.
pub fn listResourceFiles(a: Allocator, io: Io, agent_dir: []const u8, name: []const u8) ![]const ListedResource {
    return listResourceFilesInCategory(a, io, agent_dir, name, null);
}

/// Narrow a bounded manifest inspection without reopening disabled or
/// unselected categories. A null selection keeps the combined report.
pub fn listResourceFilesInCategory(a: Allocator, io: Io, agent_dir: []const u8, name: []const u8, selected_category: ?Category) ![]const ListedResource {
    try validate(name);
    const registry = try Registry.load(a, io, agent_dir);
    for (registry.items.items) |pkg| {
        if (!eq(pkg.name, name)) continue;
        const use_skills = pkg.loads(.skills) and (selected_category == null or selected_category.? == .skills);
        const use_prompts = pkg.loads(.prompts) and (selected_category == null or selected_category.? == .prompts);
        if (!use_skills and !use_prompts) return &.{};
        const info = try manifestForRegisteredConfig(a, io, pkg, use_skills, use_prompts);
        var out: std.ArrayList(ListedResource) = .empty;
        for ([_]Category{ .skills, .prompts }) |category| {
            for (if (category == .skills) info.skills else info.prompts) |item| {
                if (!item.file) continue;
                const relative = resourceRelative(pkg.path, item.path) orelse return error.UnsafeResourcePath;
                const path = try a.dupe(u8, relative);
                for (path) |*c| if (resourceSep(c.*)) {
                    c.* = '/';
                };
                validateResourceKey(path) catch continue;
                for (out.items) |entry| {
                    if (entry.category == category and sameResourcePath(entry.path, path)) break;
                } else try out.append(a, .{ .category = category, .path = path, .enabled = pkg.includesFile(category, item.path) });
            }
        }
        return out.items;
    }
    return error.PackageNotFound;
}

/// Only an explicit file from the selected manifest category is eligible.
fn changeExcludedFile(a: Allocator, io: Io, pkg: *Package, change: ConfigChange, spelling: []const u8) !bool {
    const normalized_spelling = try configResourceKey(spelling);
    const prefer_skills = change.category == .skills;
    const info = try manifestForRegisteredConfig(a, io, pkg.*, prefer_skills, !prefer_skills);
    const relative = for (if (prefer_skills) info.skills else info.prompts) |item| {
        if (!item.file) continue;
        const path = resourceRelative(pkg.path, item.path) orelse return error.UnsafeResourcePath;
        if (sameResourcePath(path, normalized_spelling)) break path;
    } else return error.PackageResourceNotDeclared;
    const current = pkg.exclusions(change.category);
    var next: std.ArrayList([]const u8) = .empty;
    var had = false;
    for (current) |key| {
        if (sameResourcePath(key, relative)) had = true else try next.append(a, key);
    }
    if (had == !change.enabled) return false;
    if (!change.enabled) {
        if (next.items.len >= max_exclusions) return error.TooManyPackageExclusions;
        const canonical = try a.dupe(u8, relative);
        for (canonical) |*c| if (resourceSep(c.*)) {
            c.* = '/';
        };
        try validateResourceKey(canonical);
        try next.append(a, canonical);
    }
    const exclusions: ?[]const []const u8 = if (next.items.len == 0) null else next.items;
    switch (change.category) {
        .skills => pkg.excluded_skills = exclusions,
        .prompts => pkg.excluded_prompts = exclusions,
    }
    return true;
}

/// Change only an exact registered name and category. A category disable needs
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
        if (change.resource) |path| {
            if (!(try changeExcludedFile(a, io, pkg, change, path))) return false;
            try registry.save(a, io);
            return true;
        }
        if (pkg.loads(change.category) == change.enabled) return false;
        if (change.enabled) {
            const info = try manifestForRegisteredConfig(a, io, pkg.*, change.category == .skills, change.category == .prompts);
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

/// Read an alternate selector as registry identity only. Never resolve or
/// open the spelling. The caller supplies the already selected registry.
fn directRegistrySelector(rows: []const Package, cwd: ?[]const u8, selector: []const u8) !?usize {
    return directRegistrySelectorWithNested(rows, cwd, selector, false);
}

fn directRegistrySelectorWithNested(rows: []const Package, cwd: ?[]const u8, selector: []const u8, allow_nested: bool) !?usize {
    const base = cwd orelse return null;
    const relative = if (std.mem.startsWith(u8, selector, "./"))
        selector[2..]
    else if (allow_nested and std.mem.indexOfScalar(u8, selector, '/') != null)
        selector
    else
        return null;
    if ((!allow_nested and std.mem.indexOfScalar(u8, relative, '/') != null) or std.mem.indexOf(u8, relative, "..") != null or
        !@import("configured_files.zig").isPortableRelativePath(relative) or !isLiteralLocalRegistryIdentity(base))
        return null;
    if (@import("builtin").os.tag == .windows and std.mem.indexOfScalar(u8, base, '/') != null)
        return null;

    for (rows) |row| {
        if (row.path.len != base.len + 1 + relative.len or !std.mem.startsWith(u8, row.path, base) or
            row.path[base.len] != std.fs.path.sep_str[0] or !literalRegistryRelativeSuffix(row.path[base.len + 1 ..], relative))
            continue;
        if (!isLiteralLocalRegistryIdentity(row.path)) return null;
        // This is an exact stored path. Retain the old cross-field refusal.
        return uniqueRegistrySelector(rows, row.path);
    }
    return null;
}

fn literalRegistryRelativeSuffix(stored: []const u8, relative: []const u8) bool {
    if (stored.len != relative.len) return false;
    for (stored, relative) |held, spelling| {
        if (held != (if (spelling == '/') std.fs.path.sep_str[0] else spelling)) return false;
    }
    return true;
}

/// Local packages are referenced by path, so update only revalidates them.
pub fn verify(gpa: Allocator, io: Io, agent_dir: []const u8, name: ?[]const u8) !usize {
    return verifyRegistered(gpa, io, agent_dir, name, null);
}

pub fn verifyFromCwd(gpa: Allocator, io: Io, agent_dir: []const u8, cwd: []const u8, selector: []const u8) !usize {
    return verifyRegistered(gpa, io, agent_dir, selector, cwd);
}

fn verifyRegistered(gpa: Allocator, io: Io, agent_dir: []const u8, name: ?[]const u8, cwd: ?[]const u8) !usize {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const registry = try Registry.load(a, io, agent_dir);
    const rows = registry.items.items;
    const selected: []const Package = if (name) |selector| exact: {
        const index = if (try uniqueRegistrySelector(rows, selector)) |exact_index|
            exact_index
        else
            (try directRegistrySelector(rows, cwd, selector)) orelse return error.PackageNotFound;
        break :exact rows[index..][0..1];
    } else rows;
    var count: usize = 0;
    for (selected) |p| {
        const info = try manifest(a, io, p.path);
        if (!eq(info.name, p.name)) return error.PackageNameChanged;
        if (info.skills.len == 0 and info.prompts.len == 0) return error.NoNativePackageResources;
        count += 1;
    }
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

test "registered palette declarations accept bounded literal JSON only before any member read" {
    const t = std.testing;
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const absent = try decodeManifest(a, "{\"name\":\"owned\"}");
    try t.expectEqual(@as(usize, 0), (try declaredPaletteNames(a, absent.pi, 4)).len);
    const empty = try decodeManifest(a, "{\"pi\":{\"themes\":[]}}");
    try t.expectEqual(@as(usize, 0), (try declaredPaletteNames(a, empty.pi, 0)).len);
    const literal = try decodeManifest(a, "{\"pi\":{\"themes\":[\"./themes/one.json\",\"two.json\"]}}");
    const names = try declaredPaletteNames(a, literal.pi, 2);
    try t.expectEqualStrings("themes/one.json", names[0]);
    try t.expectEqualStrings("two.json", names[1]);
    try t.expectError(error.TooManyPackagePalettes, declaredPaletteNames(a, literal.pi, 1));

    for ([_][]const u8{
        "{\"pi\":{\"themes\":[\"../escape.json\"]}}",
        "{\"pi\":{\"themes\":[\"http://invalid.example/theme.json\"]}}",
        "{\"pi\":{\"themes\":[\"themes/*.json\"]}}",
        "{\"pi\":{\"themes\":[\"themes/CON.json\"]}}",
        "{\"pi\":{\"themes\":[\"themes/one.json:extra\"]}}",
        "{\"pi\":{\"themes\":[\"/themes/one.json\"]}}",
    }) |raw| {
        const bad = try decodeManifest(a, raw);
        try t.expectError(error.InvalidPackagePalettePath, declaredPaletteNames(a, bad.pi, 4));
    }
    const same = try decodeManifest(a, "{\"pi\":{\"themes\":[\"themes/one.json\",\"./themes/one.json\"]}}");
    try t.expectError(error.DuplicatePackagePalettePath, declaredPaletteNames(a, same.pi, 4));
    const malformed = try decodeManifest(a, "{\"pi\":{\"themes\":[3]}}");
    try t.expectError(error.BadPackageManifest, declaredPaletteNames(a, malformed.pi, 4));
    try t.expectError(error.InvalidPackagePaletteRoot, paletteRootPrefix("./not-registered"));
}

test "registered empty pi conventional palettes remain flat bounded and untyped" {
    const t = std.testing;
    const plain = t.io;
    const Probe = struct {
        threadlocal var leaf_stats: usize = 0;
        threadlocal var ignore_stats: usize = 0;
        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            const leaf = std.fs.path.basename(path);
            if (!eq(leaf, "package.json") and std.mem.endsWith(u8, leaf, ".json")) leaf_stats += 1;
            for ([_][]const u8{ ".gitignore", ".ignore", ".fdignore" }) |name|
                if (eq(leaf, name)) {
                    ignore_stats += 1;
                };
            return std.testing.io.vtable.dirStatFile(userdata, dir, path, options);
        }
        fn reset() void {
            leaf_stats = 0;
            ignore_stats = 0;
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var memory = std.heap.ArenaAllocator.init(t.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    try tmp.dir.createDirPath(plain, "owned/themes/nested");
    const row: Package = .{ .name = "fictional-palettes", .path = try tmp.dir.realPathFileAlloc(plain, "owned", a) };
    const manifest_path = "owned/package.json";
    const empty_pi = "{\"name\":\"fictional-palettes\",\"pi\":{}}";
    try tmp.dir.writeFile(plain, .{ .sub_path = manifest_path, .data = empty_pi });
    try tmp.dir.writeFile(plain, .{ .sub_path = "owned/themes/z.json", .data = "last" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "owned/themes/a.json", .data = "first" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "owned/themes/.hidden.json", .data = "must not read" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "owned/themes/nested/deep.json", .data = "must not read" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "owned/themes/notes.JSON", .data = "not an upstream lowercase JSON leaf" });
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    defer Probe.reset();

    Probe.reset();
    const first = try declaredPaletteFilesForRegistered(a, t.allocator, io, row, 2, null, true);
    try t.expectEqual(@as(usize, 2), first.len);
    try t.expectEqualStrings("first", first[0]);
    try t.expectEqualStrings("last", first[1]);
    try t.expectEqual(@as(usize, 4), Probe.leaf_stats);

    Probe.reset();
    try t.expectError(error.TooManyPackagePalettes, declaredPaletteFilesForRegistered(a, t.allocator, io, row, 1, null, true));
    try t.expectEqual(@as(usize, 0), Probe.leaf_stats);
    for ([_][]const u8{ ".gitignore", ".ignore", ".fdignore" }) |name| {
        const path = try std.fs.path.join(a, &.{ "owned", "themes", name });
        try tmp.dir.writeFile(plain, .{ .sub_path = path, .data = "*" });
        Probe.reset();
        try t.expectEqual(@as(usize, 0), (try declaredPaletteFilesForRegistered(a, t.allocator, io, row, 1, null, true)).len);
        try t.expectEqual(@as(usize, 0), Probe.leaf_stats);
        try t.expectEqual(@as(usize, 0), Probe.ignore_stats);
        try tmp.dir.deleteFile(plain, path);
    }

    for ([_][]const u8{
        "{\"name\":\"fictional-palettes\"}",
        "{\"name\":\"fictional-palettes\",\"pi\":{\"themes\":[]}}",
        "{\"name\":\"fictional-palettes\",\"pi\":{\"prompts\":[]}}",
    }) |denied| {
        try tmp.dir.writeFile(plain, .{ .sub_path = manifest_path, .data = denied });
        Probe.reset();
        try t.expectEqual(@as(usize, 0), (try declaredPaletteFilesForRegistered(a, t.allocator, io, row, 2, null, true)).len);
        try t.expectEqual(@as(usize, 0), Probe.leaf_stats);
    }
    try tmp.dir.writeFile(plain, .{ .sub_path = manifest_path, .data = empty_pi });
    Probe.reset();
    try t.expectEqual(@as(usize, 0), (try declaredPaletteFiles(a, t.allocator, io, row, 2)).len);
    try t.expectEqual(@as(usize, 0), (try declaredPaletteFilesForRegistered(a, t.allocator, io, row, 2, null, false)).len);
    try t.expectEqual(@as(usize, 0), (try declaredPaletteFilesForRegistered(a, t.allocator, io, row, 2, &.{"themes/a.json"}, true)).len);
    try t.expectEqual(@as(usize, 0), (try declaredPaletteFilesForRegistered(a, t.allocator, io, row, 2, &.{}, true)).len);
    var disabled = row;
    disabled.skills_enabled = false;
    disabled.prompts_enabled = false;
    try t.expectEqual(@as(usize, 0), (try declaredPaletteFilesForRegistered(a, t.allocator, io, disabled, 2, null, true)).len);
    try t.expectEqual(@as(usize, 0), Probe.leaf_stats);
    var wrong = row;
    wrong.name = "different-identity";
    try t.expectError(error.PackagePaletteIdentityChanged, declaredPaletteFilesForRegistered(a, t.allocator, io, wrong, 2, null, true));
    try t.expectEqual(@as(usize, 0), Probe.leaf_stats);

    for (0..max_palette_declarations - 2) |i| {
        const name = try std.fmt.allocPrint(a, "owned/themes/m{d}.json", .{i});
        try tmp.dir.writeFile(plain, .{ .sub_path = name, .data = "ordinary" });
    }
    try t.expectEqual(@as(usize, max_palette_declarations), (try declaredPaletteFilesForRegistered(a, t.allocator, io, row, max_palette_declarations, null, true)).len);
    try tmp.dir.writeFile(plain, .{ .sub_path = "owned/themes/overflow.json", .data = "must not read" });
    Probe.reset();
    try t.expectError(error.TooManyPackagePalettes, declaredPaletteFilesForRegistered(a, t.allocator, io, row, max_palette_declarations + 1, null, true));
    try t.expectEqual(@as(usize, 0), Probe.leaf_stats);
}

test "owned package manifest summary counts inert declarations without resolving them" {
    const t = std.testing;
    const fixture = try t.allocator.dupe(u8,
        \\{"name":"@fixture/metadata","version":"1.2.3","scripts":{"install":"NEVER RUN"},
        \\"dependencies":{"fixture-a":"file:unread"},"optionalDependencies":{"fixture-b":"*"},"peerDependencies":{"fixture-peer":"*"},
        \\"pi":{"extensions":["never-import.ts"],"skills":[],"themes":["themes/*.json","!themes/private.json"]}}
    );
    defer t.allocator.free(fixture);
    var summary = try inspectManifest(t.allocator, fixture);
    defer summary.deinit();
    @memset(fixture, 0);
    try t.expectEqualStrings("@fixture/metadata", summary.name.?);
    try t.expectEqualStrings("1.2.3", summary.version.?);
    try t.expect(summary.explicit_pi);
    try t.expectEqual(@as(?usize, 1), summary.declarations.extensions);
    try t.expectEqual(@as(?usize, 0), summary.declarations.skills);
    try t.expectEqual(@as(?usize, null), summary.declarations.prompts);
    try t.expectEqual(@as(?usize, 2), summary.declarations.themes);
    for ([_]usize{ summary.scripts, summary.dependencies, summary.optional_dependencies, summary.peer_dependencies }) |count|
        try t.expectEqual(@as(usize, 1), count);

    var conventional = try inspectManifest(t.allocator, "{}");
    defer conventional.deinit();
    try t.expect(conventional.name == null and conventional.version == null and !conventional.explicit_pi and
        conventional.declarations.skills == null and conventional.scripts == 0);
}

test "inert package manifest summary validates bounded structure before returning" {
    const t = std.testing;
    for ([_][]const u8{
        "{\"pi\":[]}",
        "{\"pi\":{\"extensions\":[null]}}",
        "{\"pi\":{\"themes\":\"not-an-array\"}}",
        "{\"scripts\":[\"nothing\"]}",
        "{\"dependencies\":{\"x\":false}}",
        "{\"version\":17}",
        "{\"name\":\"line\\ncontrol\"}",
    }) |input| try t.expectError(error.BadPackageManifest, inspectManifest(t.allocator, input));
    const large = try t.allocator.alloc(u8, max_bytes + 1);
    defer t.allocator.free(large);
    @memset(large, ' ');
    try t.expectError(error.PackageManifestTooLarge, inspectManifest(t.allocator, large));
}

test "typed package viability keeps unknown selections and uses the native exclusion identity" {
    const t = std.testing;
    const row: Package = .{
        .name = "fictional",
        .path = if (@import("builtin").os.tag == .windows) "C:\\Owned\\fictional" else "/Owned/fictional",
        .excluded_skills = &.{"skills/hidden.md"},
        .excluded_prompts = &.{"prompts/blocked.md"},
    };
    try t.expect(row.mayContribute(.skills, null));
    try t.expect(!row.mayContribute(.skills, &.{}));
    try t.expect(!row.mayContribute(.skills, &.{"./skills/hidden.md"}));
    try t.expect(!row.mayContribute(.prompts, &.{"prompts/blocked.md"}));
    try t.expect(row.mayContribute(.prompts, &.{ "prompts/blocked.md", "prompts/survivor.md" }));
    try t.expect(row.mayContribute(.skills, &.{"../unvalidated.md"}));
    try t.expectEqual(@import("builtin").os.tag != .windows, row.mayContribute(.prompts, &.{"prompts/Blocked.md"}));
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

    const combined = try configOptions(&.{ "exact", "--resources" });
    try t.expectEqualStrings("exact", combined.inspect.?);
    try t.expect(combined.inspect_category == null);
    const selected = try configOptions(&.{ "--category", "skills", "exact", "--local", "--resources" });
    try t.expectEqualStrings("exact", selected.inspect.?);
    try t.expect(selected.local and selected.inspect_category.? == .skills and selected.change == null);
    try t.expectError(error.InvalidPackageArguments, configOptions(&.{ "exact", "--category", "skills" }));
    try t.expectError(error.MissingPackageName, configOptions(&.{ "--resources", "--category", "prompts" }));

    const alias = try configOptions(&.{ "exact", "--disable", "prompts", "--resource", "./prompts/check.md" });
    try t.expectEqualStrings("prompts/check.md", alias.change.?.resource.?);
    for ([_][]const u8{ "././prompts/check.md", "./../check.md", "./prompts//check.md", ".\\prompts\\check.md" }) |invalid|
        try t.expectError(error.InvalidPackageResourcePath, configOptions(&.{ "exact", "--disable", "prompts", "--resource", invalid }));
    try t.expectError(error.InvalidPackageResourcePath, validateResourceKey("./prompts/check.md"));
}

test "registered package config binds the manifest name before member probes" {
    const t = std.testing;
    const plain = t.io;
    const gpa = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var mem = std.heap.ArenaAllocator.init(gpa);
    defer mem.deinit();
    const a = mem.allocator();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(plain, &buf)];

    const profile_dir = try std.fs.path.join(a, &.{ root, "profile" });
    const package_dir = try std.fs.path.join(a, &.{ root, "owned-bundle" });
    const registry_leaf = "profile/packages.json";
    const manifest_leaf_path = "owned-bundle/package.json";
    const skill_member = "skills/lesson.md";
    const prompt_member = "prompts/lesson.md";
    const admitted_name = "fictional-config";
    const row: Package = .{ .name = admitted_name, .path = package_dir, .skills_enabled = false };
    const original_registry = try std.json.Stringify.valueAlloc(a, [_]Package{row}, .{ .emit_null_optional_fields = false });
    try tmp.dir.createDirPath(plain, "profile");
    try tmp.dir.createDirPath(plain, "owned-bundle/skills");
    try tmp.dir.createDirPath(plain, "owned-bundle/prompts");
    try tmp.dir.writeFile(plain, .{ .sub_path = registry_leaf, .data = original_registry });
    try tmp.dir.writeFile(plain, .{ .sub_path = "owned-bundle/skills/lesson.md", .data = "fictional skill body" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "owned-bundle/prompts/lesson.md", .data = "fictional prompt body" });

    const Probe = struct {
        threadlocal var known: [3][]const u8 = .{ "", "", "" };
        threadlocal var members: [4][]const u8 = .{ "", "", "", "" };
        threadlocal var observed: [3]usize = .{ 0, 0, 0 };
        threadlocal var input_reads: [2]usize = .{ 0, 0 };
        threadlocal var member_probes: [2]usize = .{ 0, 0 };
        threadlocal var allow_members = false;
        threadlocal var unexpected: usize = 0;

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (!opts.follow_symlinks) {
                for (known, 0..) |allowed, index| {
                    if (!eq(path, allowed)) continue;
                    observed[index] += 1;
                    return std.testing.io.vtable.dirStatFile(userdata, dir, path, opts);
                }
                for (members, 0..) |member, index| {
                    if (!eq(path, member)) continue;
                    member_probes[index / 2] += 1;
                    if (!allow_members) return error.AccessDenied;
                    return std.testing.io.vtable.dirStatFile(userdata, dir, path, opts);
                }
            }
            unexpected += 1;
            return error.AccessDenied;
        }

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (opts.mode == .read_only) {
                for ([_][]const u8{ known[0], known[2] }, 0..) |source_path, index| {
                    if (!eq(path, source_path)) continue;
                    input_reads[index] += 1;
                    return std.testing.io.vtable.dirOpenFile(userdata, dir, path, opts);
                }
            }
            unexpected += 1;
            return error.AccessDenied;
        }

        fn reset(admit_members: bool) void {
            observed = .{ 0, 0, 0 };
            input_reads = .{ 0, 0 };
            member_probes = .{ 0, 0 };
            allow_members = admit_members;
            unexpected = 0;
        }

        fn expectObservations(stats: [3]usize, opened: [2]usize, probed: [2]usize) !void {
            try t.expectEqualSlices(usize, &stats, &observed);
            try t.expectEqualSlices(usize, &opened, &input_reads);
            try t.expectEqualSlices(usize, &probed, &member_probes);
            try t.expectEqual(@as(usize, 0), unexpected);
        }
    };
    Probe.known = .{
        try std.fs.path.join(a, &.{ profile_dir, "packages.json" }),
        package_dir,
        try std.fs.path.join(a, &.{ package_dir, "package.json" }),
    };
    Probe.members = .{
        try std.fs.path.join(a, &.{ package_dir, "skills" }),
        try std.fs.path.join(a, &.{ package_dir, "skills", "lesson.md" }),
        try std.fs.path.join(a, &.{ package_dir, "prompts" }),
        try std.fs.path.join(a, &.{ package_dir, "prompts", "lesson.md" }),
    };
    defer {
        Probe.known = .{ "", "", "" };
        Probe.members = .{ "", "", "", "" };
        Probe.reset(false);
    }
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.open;
    const guarded: Io = .{ .userdata = plain.userdata, .vtable = &table };

    const disable_member: ConfigChange = .{ .name = admitted_name, .category = .prompts, .enabled = false, .resource = prompt_member };
    const reenable_skills: ConfigChange = .{ .name = admitted_name, .category = .skills, .enabled = true };
    const disable_already: ConfigChange = .{ .name = admitted_name, .category = .skills, .enabled = false };
    const ordinary_members = ",\"pi\":{\"skills\":[\"skills/lesson.md\"],\"prompts\":[\"prompts/lesson.md\"]}}";
    try tmp.dir.writeFile(plain, .{ .sub_path = manifest_leaf_path, .data = "{\"name\":\"fictional-renamed\"" ++ ordinary_members });

    Probe.reset(false);
    try t.expectError(error.PackageNameChanged, listResourceFiles(a, guarded, profile_dir, admitted_name));
    try t.expectError(error.PackageNameChanged, setCategory(gpa, guarded, profile_dir, disable_member));
    try t.expectError(error.PackageNameChanged, setCategory(gpa, guarded, profile_dir, reenable_skills));
    try Probe.expectObservations(.{ 3, 3, 3 }, .{ 3, 3 }, .{ 0, 0 });
    try t.expectEqualStrings(original_registry, try tmp.dir.readFileAlloc(plain, registry_leaf, a, .limited(4096)));

    Probe.reset(false);
    try t.expect(!(try setCategory(gpa, guarded, profile_dir, disable_already)));
    try Probe.expectObservations(.{ 1, 0, 0 }, .{ 1, 0 }, .{ 0, 0 });
    try t.expectEqualStrings(original_registry, try tmp.dir.readFileAlloc(plain, registry_leaf, a, .limited(4096)));

    try tmp.dir.writeFile(plain, .{ .sub_path = manifest_leaf_path, .data = "{\"name\":\"fictional-config\",\"pi\":{\"prompts\":true}}" });
    Probe.reset(false);
    try t.expectError(error.BadPackageManifest, listResourceFiles(a, guarded, profile_dir, admitted_name));
    try Probe.expectObservations(.{ 1, 1, 1 }, .{ 1, 1 }, .{ 0, 0 });

    try tmp.dir.writeFile(plain, .{ .sub_path = manifest_leaf_path, .data = "{\"name\":\"fictional-config\"" ++ ordinary_members });
    Probe.reset(true);
    const visible = try listResourceFiles(a, guarded, profile_dir, admitted_name);
    try t.expectEqual(@as(usize, 1), visible.len);
    try t.expectEqual(Category.prompts, visible[0].category);
    try t.expectEqualStrings(prompt_member, visible[0].path);
    try t.expect(visible[0].enabled);
    try Probe.expectObservations(.{ 1, 1, 1 }, .{ 1, 1 }, .{ 0, 2 });
    try t.expectEqualStrings(original_registry, try tmp.dir.readFileAlloc(plain, registry_leaf, a, .limited(4096)));

    // Positive changes use only this owned registry and the same declared files.
    try t.expect(try setCategory(gpa, plain, profile_dir, disable_member));
    try t.expect(try setCategory(gpa, plain, profile_dir, reenable_skills));
    const changed = try listResourceFiles(a, plain, profile_dir, admitted_name);
    try t.expectEqual(@as(usize, 2), changed.len);
    try t.expectEqual(Category.skills, changed[0].category);
    try t.expectEqualStrings(skill_member, changed[0].path);
    try t.expect(changed[0].enabled);
    try t.expectEqual(Category.prompts, changed[1].category);
    try t.expectEqualStrings(prompt_member, changed[1].path);
    try t.expect(!changed[1].enabled);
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

test "registered empty pi admits only enabled conventional Markdown directories" {
    const t = std.testing;
    const plain = t.io;
    const Probe = struct {
        threadlocal var skills: usize = 0;
        threadlocal var prompts: usize = 0;
        threadlocal var outside: usize = 0;

        fn reset() void {
            skills = 0;
            prompts = 0;
            outside = 0;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            const leaf = std.fs.path.basename(path);
            if (eq(leaf, "skills")) skills += 1;
            if (eq(leaf, "prompts")) prompts += 1;
            if (eq(leaf, "unowned.md")) outside += 1;
            return std.testing.io.vtable.dirStatFile(userdata, dir, path, flags);
        }

        fn counts(wanted_skills: usize, wanted_prompts: usize) !void {
            try std.testing.expectEqual(wanted_skills, skills);
            try std.testing.expectEqual(wanted_prompts, prompts);
            try std.testing.expectEqual(@as(usize, 0), outside);
        }

        fn none() !void {
            try counts(0, 0);
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var test_arena = std.heap.ArenaAllocator.init(t.allocator);
    defer test_arena.deinit();
    const a = test_arena.allocator();
    try tmp.dir.createDirPath(plain, "fixture/skills");
    try tmp.dir.createDirPath(plain, "fixture/prompts");
    const pkg_dir = try tmp.dir.realPathFileAlloc(plain, "fixture", a);
    const registered: Package = .{ .name = "registered-empty", .path = pkg_dir };
    const metadata = "fixture/package.json";
    const empty_pi = "{\"name\":\"registered-empty\",\"pi\":{}}";
    try tmp.dir.writeFile(plain, .{ .sub_path = metadata, .data = empty_pi });

    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    defer Probe.reset();

    Probe.reset();
    const admitted = try manifestForMembers(a, io, registered, true, true, .{});
    try t.expectEqual(@as(usize, 1), admitted.skills.len);
    try t.expect(!admitted.skills[0].file and admitted.skills[0].held_member == null);
    try t.expectEqualStrings(try std.fs.path.join(a, &.{ pkg_dir, "skills" }), admitted.skills[0].path);
    try t.expectEqual(@as(usize, 1), admitted.prompts.len);
    try t.expect(!admitted.prompts[0].file and admitted.prompts[0].held_member == null);
    try t.expectEqualStrings(try std.fs.path.join(a, &.{ pkg_dir, "prompts" }), admitted.prompts[0].path);
    try Probe.counts(1, 1);

    Probe.reset();
    const prompts_only = try manifestForMembers(a, io, registered, false, true, .{});
    try t.expectEqual(@as(usize, 0), prompts_only.skills.len);
    try t.expectEqual(@as(usize, 1), prompts_only.prompts.len);
    try Probe.counts(0, 1);

    Probe.reset();
    const skills_only = try manifestForMembers(a, io, registered, true, false, .{});
    try t.expectEqual(@as(usize, 1), skills_only.skills.len);
    try t.expectEqual(@as(usize, 0), skills_only.prompts.len);
    try Probe.counts(1, 0);

    Probe.reset();
    const installation = try manifestFor(a, io, pkg_dir, true, true);
    try t.expectEqual(@as(usize, 0), installation.skills.len);
    try t.expectEqual(@as(usize, 0), installation.prompts.len);
    const registry_config = try manifestForRegisteredConfig(a, io, registered, true, true);
    try t.expectEqual(@as(usize, 0), registry_config.skills.len);
    try t.expectEqual(@as(usize, 0), registry_config.prompts.len);
    const skill_typed = try manifestForMembers(a, io, registered, true, true, .{ .skills = &.{"skills/kept/SKILL.md"} });
    try t.expectEqual(@as(usize, 0), skill_typed.skills.len);
    try t.expectEqual(@as(usize, 0), skill_typed.prompts.len);
    const prompt_typed = try manifestForMembers(a, io, registered, true, false, .{ .prompts = &.{"prompts/kept.md"} });
    try t.expectEqual(@as(usize, 0), prompt_typed.skills.len);
    try t.expectEqual(@as(usize, 0), prompt_typed.prompts.len);
    const palette_typed = try manifestForMembers(a, io, registered, false, true, .{ .palette_filter_present = true });
    try t.expectEqual(@as(usize, 0), palette_typed.prompts.len);
    try Probe.none();

    var disabled = registered;
    disabled.skills_enabled = false;
    Probe.reset();
    const skills_disabled = try manifestForMembers(a, io, disabled, true, true, .{});
    try t.expectEqual(@as(usize, 0), skills_disabled.skills.len);
    try t.expectEqual(@as(usize, 1), skills_disabled.prompts.len);
    try Probe.counts(0, 1);
    disabled.skills_enabled = null;
    disabled.prompts_enabled = false;
    Probe.reset();
    const prompts_disabled = try manifestForMembers(a, io, disabled, true, true, .{});
    try t.expectEqual(@as(usize, 1), prompts_disabled.skills.len);
    try t.expectEqual(@as(usize, 0), prompts_disabled.prompts.len);
    try Probe.counts(1, 0);

    const withheld = [_][]const u8{
        "{\"name\":\"registered-empty\",\"pi\":{\"skills\":[]}}",
        "{\"name\":\"registered-empty\",\"pi\":{\"prompts\":[]}}",
        "{\"name\":\"registered-empty\",\"pi\":{\"changelogPath\":\"ordinary-changes.md\"}}",
    };
    for (withheld) |declaration| {
        try tmp.dir.writeFile(plain, .{ .sub_path = metadata, .data = declaration });
        Probe.reset();
        const result = try manifestForMembers(a, io, registered, true, true, .{});
        try t.expectEqual(@as(usize, 0), result.skills.len);
        try t.expectEqual(@as(usize, 0), result.prompts.len);
        try Probe.none();
    }

    try tmp.dir.writeFile(plain, .{ .sub_path = metadata, .data = "{\"name\":\"different-package\",\"pi\":{}}" });
    Probe.reset();
    try t.expectError(error.PackageNameChanged, manifestForMembers(a, io, registered, true, true, .{}));
    try Probe.none();
    try t.expectError(error.PackageNameChanged, manifestForMembers(a, io, registered, false, true, .{}));
    try Probe.none();

    try tmp.dir.writeFile(plain, .{ .sub_path = metadata, .data = "{\"name\":\"registered-empty\",\"pi\":{\"skills\":[\"../unowned.md\"]}}" });
    Probe.reset();
    try t.expectError(error.UnsafeResourcePath, manifestForMembers(a, io, registered, true, true, .{}));
    try Probe.none();
}

test "package selector review uses the native lexical grammar and returns counts only" {
    const t = std.testing;
    const input =
        \\{"name":"fictional-package","pi":{
        \\ "prompts":["*.md","prompts/alarms.md","prompts/**/*.md","../beyond.md","never-copy-label\u0000x"],
        \\ "skills":["skills/example","skills/*.md","C:/private/ignored"],
        \\ "extensions":["never-loaded.zig"],"themes":["never-loaded.json"]}}
    ;
    const review = try inspectSelectors(t.allocator, input);
    try t.expect(review.explicit_pi);
    try t.expectEqualDeep(SelectorCounts{
        .compatible = 2,
        .unsupported_pattern = 1,
        .unsafe_spelling = 1,
        .malformed = 1,
    }, review.prompts.?);
    try t.expectEqualDeep(SelectorCounts{
        .compatible = 1,
        .unsupported_pattern = 1,
        .unsafe_spelling = 1,
    }, review.skills.?);
    const output = try std.json.Stringify.valueAlloc(t.allocator, review, .{});
    defer t.allocator.free(output);
    try t.expect(std.mem.indexOf(u8, output, "never-copy-label") == null);
    try t.expect(std.mem.indexOf(u8, output, "never-loaded") == null);
    try t.expect(std.mem.indexOf(u8, output, "C:/") == null);
}

test "package selector review distinguishes absent from explicitly empty categories" {
    const t = std.testing;
    const defaults = try inspectSelectors(t.allocator, "{\"name\":\"fixture\"}");
    try t.expect(!defaults.explicit_pi and defaults.prompts == null and defaults.skills == null);
    const explicit = try inspectSelectors(t.allocator, "{\"pi\":{\"prompts\":[]}}");
    try t.expect(explicit.explicit_pi and explicit.skills == null);
    try t.expectEqualDeep(SelectorCounts{}, explicit.prompts.?);
    try t.expectError(error.BadPackageManifest, inspectSelectors(t.allocator, "{\"pi\":{\"skills\":{}}}"));
}

test "package inventory preview reports only exact distinct supplied Markdown matches" {
    const t = std.testing;
    const a = t.allocator;
    const manifest_bytes =
        \\{"pi":{"prompts":["private/yes.md","private/yes.md","private/no.md","private/*.md","private/**/*.md",
        \\ "../not-admitted.md",7,"private","private//yes.md"]}}
    ;
    const result = try reviewFileInventory(a, manifest_bytes, .prompts, &.{
        "private/yes.md", "private/yes.md", "private/YES.md", "unrelated.md",
    });
    try t.expectEqual(.explicit_selectors, result.mode);
    try t.expectEqual(3, result.supplied_unique);
    try t.expectEqual(1, result.duplicate_supplied);
    try t.expectEqual(1, result.literal_hits);
    try t.expectEqual(1, result.literal_misses);
    try t.expectEqualDeep(FileSelectorDiagnostics{
        .duplicate_literals = 1,
        .indeterminate = 3,
        .unsupported = 1,
        .unsafe = 1,
        .malformed = 1,
    }, result.selectors);
    const text = try std.json.Stringify.valueAlloc(a, result, .{});
    defer a.free(text);
    try t.expect(std.mem.indexOf(u8, text, "private") == null);
    try t.expect(std.mem.indexOf(u8, text, "unrelated") == null);
    const folded = try reviewFileInventory(a, "{\"pi\":{\"prompts\":[\"one.md\"]}}", .prompts, &.{"ONE.md"});
    try t.expect(folded.literal_hits == 0 and folded.literal_misses == 1);
}

test "package inventory preview preserves absence and empty declaration modes without discovering defaults" {
    const t = std.testing;
    const a = t.allocator;
    const supplied: []const []const u8 = &.{"skills/known.md"};
    const cases = [_]struct { bytes: []const u8, mode: FileSelectionMode }{
        .{ .bytes = "{}", .mode = .conventional_default },
        .{ .bytes = "{\"pi\":{\"prompts\":[]}}", .mode = .omitted_category },
        .{ .bytes = "{\"pi\":{\"skills\":[]}}", .mode = .explicit_empty },
    };
    for (cases) |case| {
        const result = try reviewFileInventory(a, case.bytes, .skills, supplied);
        try t.expectEqual(case.mode, result.mode);
        try t.expect(result.supplied_unique == 1 and result.literal_hits == 0 and result.literal_misses == 0);
    }
    try t.expectError(error.BadPackageManifest, reviewFileInventory(a, "{\"pi\":{\"skills\":{}}}", .skills, supplied));
    try t.expectError(error.InvalidPackageResourcePath, reviewFileInventory(a, "{}", .skills, &.{"../not-a-key.md"}));
    const over_limit = [_][]const u8{"valid.md"} ** (max_inventory_files + 1);
    try t.expectError(error.PackageInventoryTooLarge, reviewFileInventory(a, "{}", .skills, &over_limit));
}

test "package update preview distinguishes material manifest change without returning private labels" {
    const t = std.testing;
    const a = t.allocator;
    const before =
        \\{"name":"owned-fixture","version":"1","scripts":{"first":"never-run-old","second":"never-run-same"},
        \\ "dependencies":{"owned-range":"1"},"pi":{"skills":[],"prompts":["docs/old.md","docs/shared.md"],
        \\ "extensions":["private-a"],"themes":[]}}
    ;
    const after =
        \\{"name":"owned-fixture","version":"2","scripts":{"second":"never-run-same","first":"never-run-new"},
        \\ "dependencies":{"owned-range":"1"},"optionalDependencies":{"another-private":"2"},
        \\ "pi":{"prompts":["docs/shared.md","docs/new.md","docs/new.md","docs/*.md"],
        \\ "extensions":["private-b"],"themes":[]}}
    ;
    const change = try reviewManifestChange(a, before, after);
    try t.expectEqual(.unchanged, change.identity);
    try t.expectEqual(.changed, change.version);
    try t.expectEqual(.explicit_empty, change.skills.before_mode);
    try t.expectEqual(.omitted_category, change.skills.after_mode);
    try t.expectEqual(1, change.prompts.added_literals);
    try t.expectEqual(1, change.prompts.removed_literals);
    try t.expectEqual(1, change.prompts.after_selectors.duplicate_literals);
    try t.expectEqual(1, change.prompts.after_selectors.indeterminate);
    try t.expect(change.scripts_changed and change.dependencies_changed and change.extensions_changed and !change.themes_changed);
    const report = try std.json.Stringify.valueAlloc(a, change, .{});
    defer a.free(report);
    for ([_][]const u8{ "owned-fixture", "never-run", "docs/", "owned-range", "private-a", "another-private" }) |label| {
        try t.expect(std.mem.indexOf(u8, report, label) == null);
    }
    const reorder = try reviewManifestChange(a,
        \\{"scripts":{"first":"a","second":"b"},"pi":{"prompts":["one.md","two.md"]}}
    ,
        \\{"pi":{"prompts":["two.md","one.md"]},"scripts":{"second":"b","first":"a"}}
    );
    try t.expect(!reorder.scripts_changed and !reorder.dependencies_changed and
        reorder.prompts.added_literals == 0 and reorder.prompts.removed_literals == 0);
    try t.expectError(error.BadPackageManifest, reviewManifestChange(a, "{}", "{\"scripts\":{\"invalid\":false}}"));
}

test "directory package snapshot reads the exact literal and returns only redacted reviews" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const existing =
        \\{"name":"private-fixture-name","scripts":{"prepare":"never-run-this"},"pi":{"prompts":["private/a.md"]}}
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = manifest_leaf, .data = existing });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "unrelated.json", .data = "not a valid manifest" });
    const before = try tmp.dir.statFile(t.io, manifest_leaf, .{ .follow_symlinks = false });
    const snapshot = try reviewManifestSnapshot(a, t.io, tmp.dir, .{
        .category = .prompts,
        .supplied = &.{"private/a.md"},
        .proposed = "{\"name\":\"private-fixture-name\",\"pi\":{\"prompts\":[\"private/b.md\"]}}",
    });
    try t.expectEqual(.explicit_selectors, snapshot.inventory.mode);
    try t.expect(snapshot.inventory.literal_hits == 1 and snapshot.inventory.literal_misses == 0);
    const delta = snapshot.proposed_change orelse return error.MissingChangeReview;
    try t.expect(delta.scripts_changed and delta.prompts.added_literals == 1 and delta.prompts.removed_literals == 1);
    const redacted = try std.json.Stringify.valueAlloc(a, snapshot, .{});
    defer a.free(redacted);
    for ([_][]const u8{ "private/", "private-fixture-name", "never-run", "unrelated.json", manifest_leaf }) |marker| {
        try t.expect(std.mem.indexOf(u8, redacted, marker) == null);
    }
    const without_proposal = try reviewManifestSnapshot(a, t.io, tmp.dir, .{ .category = .prompts });
    try t.expect(without_proposal.proposed_change == null and without_proposal.inventory.literal_misses == 1);
    const after = try tmp.dir.statFile(t.io, manifest_leaf, .{ .follow_symlinks = false });
    try t.expect(sameManifestIdentity(before, after));
    var changed = after;
    changed.size += 1;
    try t.expect(!sameManifestIdentity(before, changed));
    changed = after;
    changed.inode = 0;
    try t.expect(!sameManifestIdentity(before, changed));
}

test "directory package snapshot refuses absent nonregular and oversized literals" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const options: ManifestSnapshotOptions = .{ .category = .skills };
    try tmp.dir.writeFile(t.io, .{ .sub_path = "other.json", .data = "{}" });
    try t.expectError(error.FileNotFound, reviewManifestSnapshot(t.allocator, t.io, tmp.dir, options));
    try tmp.dir.createDir(t.io, manifest_leaf, .default_dir);
    try t.expectError(error.PackageManifestNotRegular, reviewManifestSnapshot(t.allocator, t.io, tmp.dir, options));
    try tmp.dir.deleteDir(t.io, manifest_leaf);
    {
        const oversized = try tmp.dir.createFile(t.io, manifest_leaf, .{ .exclusive = true });
        defer oversized.close(t.io);
        try oversized.setLength(t.io, max_bytes + 1);
    }
    try t.expectError(error.PackageManifestTooLarge, reviewManifestSnapshot(t.allocator, t.io, tmp.dir, options));
    const exact = try t.allocator.alloc(u8, max_bytes);
    defer t.allocator.free(exact);
    @memset(exact, ' ');
    @memcpy(exact[0..2], "{}");
    try tmp.dir.writeFile(t.io, .{ .sub_path = manifest_leaf, .data = exact });
    const boundary = try reviewManifestSnapshot(t.allocator, t.io, tmp.dir, options);
    try t.expectEqual(.conventional_default, boundary.inventory.mode);
}

test "directory package snapshot never follows the literal symbolic link" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "owned-target.json", .data = "{}" });
    tmp.dir.symLink(t.io, "owned-target.json", manifest_leaf, .{}) catch |reason| {
        // Windows may not grant creation of synthetic symbolic links.
        if (@import("builtin").os.tag == .windows and
            (reason == error.AccessDenied or reason == error.PermissionDenied or reason == error.FileSystem))
            return error.SkipZigTest;
        return reason;
    };
    try t.expectError(error.PackageManifestNotRegular, reviewManifestSnapshot(t.allocator, t.io, tmp.dir, .{ .category = .skills }));
}

test "local package update and removal refuse ambiguous exact registry selectors before effects" {
    const t = std.testing;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for ([_][]const u8{ "profile", "first/prompts", "second/prompts", "both/prompts" }) |sub|
        try tmp.dir.createDirPath(plain, sub);
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const first = try tmp.dir.realPathFileAlloc(plain, "first", a);
    const second = try tmp.dir.realPathFileAlloc(plain, "second", a);
    const both = try tmp.dir.realPathFileAlloc(plain, "both", a);
    const rows = [_]Package{
        .{ .name = "first-fixture", .path = first },
        .{ .name = first, .path = second },
        .{ .name = both, .path = both },
    };
    for (rows, [_][]const u8{ "first", "second", "both" }) |pkg, sub| {
        const manifest_leaf_path = try std.fmt.allocPrint(a, "{s}/package.json", .{sub});
        const member_path = try std.fmt.allocPrint(a, "{s}/prompts/picked.md", .{sub});
        const manifest_data = try std.json.Stringify.valueAlloc(a, .{
            .name = pkg.name,
            .pi = .{ .prompts = [_][]const u8{"prompts/picked.md"} },
        }, .{});
        try tmp.dir.writeFile(plain, .{ .sub_path = manifest_leaf_path, .data = manifest_data });
        try tmp.dir.writeFile(plain, .{ .sub_path = member_path, .data = "owned fictional prompt" });
    }

    const Probe = struct {
        threadlocal var registry_path: []const u8 = "";
        threadlocal var selected_root: ?[]const u8 = null;
        threadlocal var prefix: []const u8 = "";
        threadlocal var registry_stats: usize = 0;
        threadlocal var registry_opens: usize = 0;
        threadlocal var selected_manifests: usize = 0;
        threadlocal var rejected: usize = 0;

        fn selected(path: []const u8) bool {
            const root = selected_root orelse return false;
            return eq(path, root) or std.mem.startsWith(u8, path, prefix);
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (eq(path, registry_path)) {
                registry_stats += 1;
            } else if (!selected(path)) {
                rejected += 1;
                return error.AccessDenied;
            }
            return t.io.vtable.dirStatFile(userdata, dir, path, opts);
        }

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (opts.mode != .read_only) {
                rejected += 1;
                return error.AccessDenied;
            }
            if (eq(path, registry_path)) {
                registry_opens += 1;
            } else if (selected(path) and eq(std.fs.path.basename(path), "package.json")) {
                selected_manifests += 1;
            } else {
                rejected += 1;
                return error.AccessDenied;
            }
            return t.io.vtable.dirOpenFile(userdata, dir, path, opts);
        }

        fn reset() void {
            selected_root = null;
            prefix = "";
            registry_stats = 0;
            registry_opens = 0;
            selected_manifests = 0;
            rejected = 0;
        }

        fn expect(registry_reads: usize, manifests: usize) !void {
            try t.expectEqual(registry_reads, registry_stats);
            try t.expectEqual(registry_reads, registry_opens);
            try t.expectEqual(manifests, selected_manifests);
            try t.expectEqual(@as(usize, 0), rejected);
        }
    };
    const registry_leaf = "profile/packages.json";
    Probe.registry_path = try std.fs.path.join(a, &.{ profile, "packages.json" });
    defer {
        Probe.registry_path = "";
        Probe.reset();
    }
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.open;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };

    // The same two stored fields are ambiguous in either on-disk row order.
    const orders = [_][3]Package{ rows, .{ rows[1], rows[0], rows[2] } };
    for (orders) |ordered| {
        const encoded = try std.json.Stringify.valueAlloc(a, ordered, .{ .emit_null_optional_fields = false });
        try tmp.dir.writeFile(plain, .{ .sub_path = registry_leaf, .data = encoded });
        Probe.reset();
        try t.expectError(error.AmbiguousPackageSelector, verify(a, io, profile, first));
        try t.expectError(error.AmbiguousPackageSelector, remove(a, io, profile, first));
        try t.expectError(error.PackageNotFound, verify(a, io, profile, "missing-fixture"));
        try t.expect(!(try remove(a, io, profile, "missing-fixture")));
        try Probe.expect(4, 0);
        try t.expectEqualStrings(encoded, try tmp.dir.readFileAlloc(plain, registry_leaf, a, .limited(max_bytes)));
    }

    const original = try std.json.Stringify.valueAlloc(a, rows, .{ .emit_null_optional_fields = false });
    try tmp.dir.writeFile(plain, .{ .sub_path = registry_leaf, .data = original });
    const distinct = [_]struct { token: []const u8, root: []const u8 }{
        .{ .token = rows[0].name, .root = first },
        .{ .token = second, .root = second },
        // One row that matches both of its own fields is still one identity.
        .{ .token = both, .root = both },
    };
    for (distinct) |item| {
        Probe.reset();
        Probe.selected_root = item.root;
        Probe.prefix = try std.mem.concat(a, u8, &.{ item.root, std.fs.path.sep_str });
        try t.expectEqual(@as(usize, 1), try verify(a, io, profile, item.token));
        try Probe.expect(1, 1);
    }
    try t.expectEqual(@as(usize, 3), try verify(a, plain, profile, null));
    try t.expectEqualStrings(original, try tmp.dir.readFileAlloc(plain, registry_leaf, a, .limited(max_bytes)));

    try t.expect(try remove(a, plain, profile, both));
    const retained = try list(a, plain, profile);
    try t.expectEqual(@as(usize, 2), retained.len);
    try t.expectEqualStrings(rows[0].path, retained[0].path);
    try t.expectEqualStrings(rows[1].path, retained[1].path);
    try t.expectEqual(Io.File.Kind.file, (try tmp.dir.statFile(plain, "both/package.json", .{ .follow_symlinks = false })).kind);
}

test "registry saves preserve the exclusive reader limit" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path_buf);
    const profile = path_buf[0..path_len];
    const leaf = "packages.json";
    const previous = "[]";
    try tmp.dir.writeFile(io, .{ .sub_path = leaf, .data = previous });
    var registry = try Registry.load(a, io, profile);
    try registry.items.append(a, .{ .name = "x", .path = profile });
    const seed = try std.json.Stringify.valueAlloc(a, registry.items.items, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
    try t.expect(seed.len < max_bytes);
    // Extending this legal ASCII name adds exactly one encoded byte per byte.
    const full_name = try a.alloc(u8, max_bytes - seed.len + 1);
    @memset(full_name, 'x');
    registry.items.items[0].name = full_name;
    try validate(full_name);
    const exact = try std.json.Stringify.valueAlloc(a, registry.items.items, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
    try t.expectEqual(@as(usize, max_bytes), exact.len);

    try t.expectError(error.TooManyPackages, registry.save(a, io));
    try t.expectEqualStrings(previous, try tmp.dir.readFileAlloc(io, leaf, a, .limited(max_bytes)));

    const below = full_name[0 .. full_name.len - 1];
    registry.items.items[0].name = below;
    const encoded = try std.json.Stringify.valueAlloc(a, registry.items.items, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
    try t.expectEqual(@as(usize, max_bytes - 1), encoded.len);
    try registry.save(a, io);
    const reopened = try Registry.load(a, io, profile);
    try t.expectEqualStrings(encoded, reopened.original orelse return error.TestUnexpectedResult);
    try t.expectEqual(@as(usize, 1), reopened.items.items.len);
    try t.expectEqualStrings(below, reopened.items.items[0].name);
    try t.expectEqualStrings(profile, reopened.items.items[0].path);
}
