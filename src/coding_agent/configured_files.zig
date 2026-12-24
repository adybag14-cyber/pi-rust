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

/// Pure shared spelling check. A matching name grants no filesystem access.
pub fn isPortableRelativePath(path: []const u8) bool {
    return pathValid(path, "");
}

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

const Rule = union(enum) {
    allow_exact: []const u8,
    deny_exact: []const u8,
    deny_pattern: NameFilter,
};

fn sameName(left: []const u8, right: []const u8) bool {
    return if (@import("builtin").os.tag == .windows)
        std.ascii.eqlIgnoreCase(left, right)
    else
        std.mem.eql(u8, left, right);
}

/// A bounded name selector compiled once per settings scope. The optional
/// full ** component matches descendants in inventory, not in the filesystem.
const NameFilter = struct {
    prefix: []const u8,
    leaf: ?[]const u8,
    descendants: bool,

    fn parse(pattern: []const u8) ?NameFilter {
        if (pattern.len == 0 or pattern.len > 384) return null;
        if (std.mem.indexOf(u8, pattern, "**")) |start| {
            if (start != 0 and (pattern[start - 1] != '/' or !pathValid(pattern[0 .. start - 1], ""))) return null;
            const next = start + 2;
            if (next == pattern.len) return .{ .prefix = pattern[0..start], .leaf = null, .descendants = true };
            if (pattern[next] != '/') return null;
            const pattern_leaf = pattern[next + 1 ..];
            if (!leafValid(pattern_leaf)) return null;
            return .{ .prefix = pattern[0..start], .leaf = pattern_leaf, .descendants = true };
        }
        const cut = std.mem.lastIndexOfScalar(u8, pattern, '/');
        if (cut) |end| if (!pathValid(pattern[0..end], "")) return null;
        const start = if (cut) |end| end + 1 else 0;
        const pattern_leaf = pattern[start..];
        if (!leafValid(pattern_leaf)) return null;
        return .{ .prefix = pattern[0..start], .leaf = pattern_leaf, .descendants = false };
    }

    fn leafValid(leaf: []const u8) bool {
        if (leaf.len == 0 or leaf.len > 96 or leaf[leaf.len - 1] == '.') return false;
        if (!std.ascii.isAlphanumeric(leaf[0]) and leaf[0] != '*' and leaf[0] != '?') return false;
        if (std.mem.count(u8, leaf, "*") > 1) return false;
        for (leaf) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "_-.*?", byte) == null) return false;
        }
        return true;
    }

    fn matches(self: NameFilter, path: []const u8) bool {
        if (path.len <= self.prefix.len or !sameName(self.prefix, path[0..self.prefix.len])) return false;
        const last = if (std.mem.lastIndexOfScalar(u8, path, '/')) |index| index + 1 else 0;
        if (!self.descendants and last != self.prefix.len) return false;
        const pattern = self.leaf orelse return true;
        const name = path[last..];
        if (std.mem.indexOfScalar(u8, pattern, '*')) |star| {
            const suffix = pattern[star + 1 ..];
            if (name.len < star + suffix.len) return false;
            return matchFixed(pattern[0..star], name[0..star]) and matchFixed(suffix, name[name.len - suffix.len ..]);
        }
        return matchFixed(pattern, name);
    }
};

fn matchFixed(pattern: []const u8, name: []const u8) bool {
    if (pattern.len != name.len) return false;
    for (pattern, name) |rule, byte| {
        if (rule == '?') continue;
        if (rule != byte and (@import("builtin").os.tag != .windows or std.ascii.toLower(rule) != std.ascii.toLower(byte))) return false;
    }
    return true;
}

fn allowedByRules(rules: []const Rule, canonical_relative_file: []const u8) bool {
    return allowedByRulesWithBasename(rules, canonical_relative_file, null);
}

fn matchesExactRule(path: []const u8, canonical_relative_file: []const u8, basename: ?[]const u8) bool {
    if (sameName(path, canonical_relative_file)) return true;
    return if (basename) |leaf| std.mem.indexOfScalar(u8, path, '/') == null and sameName(path, leaf) else false;
}

fn allowedByRulesWithBasename(rules: []const Rule, canonical_relative_file: []const u8, basename: ?[]const u8) bool {
    return allowedByRuleCandidates(rules, canonical_relative_file, basename, basename, null);
}

fn portableBasename(path: []const u8) []const u8 {
    const start = if (std.mem.lastIndexOfScalar(u8, path, '/')) |index| index + 1 else 0;
    return path[start..];
}

fn matchesNegativeBasename(pattern: NameFilter, leaf: []const u8) bool {
    return pattern.prefix.len == 0 and !pattern.descendants and pattern.matches(leaf);
}

fn allowedByRuleCandidates(rules: []const Rule, canonical_relative_file: []const u8, basename: ?[]const u8, negative_basename: ?[]const u8, marker_parent: ?[]const u8) bool {
    var listed: ?bool = null;
    var pattern_excluded = false;
    for (rules) |rule| switch (rule) {
        .allow_exact => |path| {
            if (matchesExactRule(path, canonical_relative_file, basename)) listed = true;
        },
        .deny_exact => |path| {
            if (matchesExactRule(path, canonical_relative_file, basename)) listed = false;
        },
        .deny_pattern => |pattern| {
            const matches_leaf = if (negative_basename) |leaf| matchesNegativeBasename(pattern, leaf) else false;
            const matches_parent = if (marker_parent) |parent|
                pattern.matches(parent) or matchesNegativeBasename(pattern, portableBasename(parent))
            else
                false;
            pattern_excluded = pattern_excluded or pattern.matches(canonical_relative_file) or matches_leaf or matches_parent;
        },
    };
    // The last exact decision outranks exclusions, but cannot add a new
    // candidate: this helper is called only for an already admitted file.
    return listed orelse !pattern_excluded;
}

/// Prove that a directory produces no member under a pure recursive deny
/// policy. Leave mixed, literal and filename-pattern policies to the scanner.
fn deniesWholeDirectory(rules: []const Rule, logical: []const u8) bool {
    var covered = false;
    for (rules) |rule| switch (rule) {
        .allow_exact, .deny_exact => return false,
        .deny_pattern => |pattern| {
            if (!pattern.descendants or pattern.leaf != null) return false;
            // matches() covers strict ancestors. The parser's root prefix
            // includes its slash, so handle the directory itself separately.
            if (pattern.prefix.len == 0 or pattern.matches(logical) or
                (pattern.prefix.len == logical.len + 1 and pattern.prefix[logical.len] == '/' and
                    sameName(pattern.prefix[0..logical.len], logical))) covered = true;
        },
    };
    return covered;
}

/// Internal SDK view of the existing lexical filter. No roots, handles,
/// reads or discovery decisions pass through this adapter.
pub const FilterMetadata = struct {
    pub const Pattern = NameFilter;
    pub const Decision = Rule;
    pub const validRelativeName = pathValid;
    pub const sameRelativeName = sameName;
    pub const allowsExisting = allowedByRules;

    pub fn compile(raw: []const u8) ?Pattern {
        return NameFilter.parse(raw);
    }

    pub fn matches(pattern: Pattern, path: []const u8) bool {
        return pattern.matches(path);
    }
};

/// A caller can narrow an already admitted leaf before a scanner opens it.
pub const MemberGate = struct {
    context: *const anyopaque,
    allowsFn: *const fn (*const anyopaque, []const u8) bool,
    conventional_prompts: ?ConventionalPrompts = null,
    conventional_skills: ?ConventionalSkills = null,

    pub const ConventionalSkills = struct {
        context: *anyopaque,
        prepareFn: *const fn (*anyopaque) anyerror!void,
        allowsFn: *const fn (*anyopaque, []const u8) anyerror!bool,
    };

    pub const ConventionalPrompts = struct {
        context: *anyopaque,
        prepareFn: *const fn (*anyopaque) anyerror!void,
        allowsFn: *const fn (*const anyopaque, []const u8) bool,

        pub fn attach(self: ConventionalPrompts, existing: ?MemberGate) MemberGate {
            var gate = existing orelse MemberGate{ .context = self.context, .allowsFn = allowMember };
            gate.conventional_prompts = self;
            return gate;
        }

        fn allowMember(_: *const anyopaque, _: []const u8) bool {
            return true;
        }
    };

    pub fn allows(self: MemberGate, path: []const u8) bool {
        return self.allowsFn(self.context, path);
    }
};

/// For a basename from an admitted discovery directory. No re-resolution
/// of the display path and no links, roots, alternate streams or traversal.
pub fn readOrdinaryChild(gpa: Allocator, io: Io, dir: Io.Dir, name: []const u8, limit: usize, optional: bool) !?[]u8 {
    try validateOrdinaryResourceLeaf(name);
    return readConfigured(gpa, io, dir, name, limit, optional);
}

fn validateOrdinaryResourceLeaf(name: []const u8) !void {
    if (name.len == 0 or std.mem.indexOfAny(u8, name, "/\\:\x00") != null or
        std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.ExpectedOrdinaryResourceLeaf;
}

/// Internal bridge for the existing prompt template type. No resource
/// selection or path authority is inferred from its arguments.
pub const PromptLeaf = struct {
    pub fn fromOwnedBytes(comptime Template: type, gpa: Allocator, path: []const u8, content: []const u8) !Template {
        if (!std.unicode.utf8ValidateSlice(content)) return error.InvalidMarkdown;
        const name = try gpa.dupe(u8, std.fs.path.stem(path));
        errdefer gpa.free(name);
        const full = try gpa.dupe(u8, path);
        return .{ .name = name, .path = full, .content = content };
    }

    // Keep the legacy marked-path reader, but allow it to see EOF at the
    // exact prompt cap. The shared registered-file reader stays exclusive.
    pub fn fromExplicitPath(comptime Template: type, gpa: Allocator, io: Io, path: []const u8) !Template {
        if (!std.mem.endsWith(u8, path, ".md")) return error.ExpectedMarkdown;
        const limit = Kind.prompt.fileLimit();
        const content = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(limit + 1));
        errdefer gpa.free(content);
        if (content.len > limit) return error.StreamTooLong;
        return fromOwnedBytes(Template, gpa, path, content);
    }

    pub fn readExplicitDirectoryMember(gpa: Allocator, io: Io, dir: Io.Dir, leaf: []const u8) !?[]u8 {
        try validateOrdinaryResourceLeaf(leaf);
        return readConfiguredWithPromptBoundary(gpa, io, dir, leaf, Kind.prompt.fileLimit(), true, true);
    }

    // Only the explicit ordinary CLI route uses this fixed prompt boundary.
    pub fn fromExplicitChild(comptime Template: type, gpa: Allocator, io: Io, dir: Io.Dir, path: []const u8) !Template {
        const leaf = std.fs.path.basename(path);
        try validateOrdinaryResourceLeaf(leaf);
        const content = (try readConfiguredWithPromptBoundary(gpa, io, dir, leaf, Kind.prompt.fileLimit(), false, true)).?;
        errdefer gpa.free(content);
        return fromOwnedBytes(Template, gpa, path, content);
    }
};

fn sameOrdinaryFile(expected: Io.File.Stat, observed: Io.File.Stat) bool {
    return observed.kind == .file and expected.inode == observed.inode and expected.nlink == observed.nlink and
        expected.size == observed.size and expected.mtime.toNanoseconds() == observed.mtime.toNanoseconds() and
        expected.ctime.toNanoseconds() == observed.ctime.toNanoseconds();
}

/// Open the same ordinary file that is read. Neither directory hops nor
/// the leaf are followed, and a descriptor is checked before reading.
fn readConfigured(gpa: Allocator, io: Io, dir: Io.Dir, name: []const u8, limit: usize, optional: bool) !?[]u8 {
    return readConfiguredWithPromptBoundary(gpa, io, dir, name, limit, optional, false);
}

fn readConfiguredWithPromptBoundary(gpa: Allocator, io: Io, dir: Io.Dir, name: []const u8, limit: usize, optional: bool, prompt_boundary: bool) !?[]u8 {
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
    if (!sameOrdinaryFile(entry, opened)) return error.ConfiguredResourceChanged;
    if (opened.size > limit) return error.ConfiguredResourceTooLarge;
    var buffer: [8192]u8 = undefined;
    var reader: Io.File.Reader = .init(file, io, &buffer);
    // The Zig reader's cutoff is exclusive. Only a held configured prompt
    // already measured at its positive cap needs room to observe EOF.
    const read_limit = if (prompt_boundary and limit != 0 and limit <= Kind.prompt.fileLimit() and opened.size == limit)
        limit + 1
    else
        limit;
    const bytes = try reader.interface.allocRemaining(gpa, .limited(read_limit));
    errdefer gpa.free(bytes);
    if (bytes.len > limit) return error.ConfiguredResourceTooLarge;
    if (bytes.len != opened.size or !sameOrdinaryFile(opened, try file.stat(io))) return error.ConfiguredResourceChanged;
    return bytes;
}

/// A leaf already selected in an explicit palette directory.
pub fn readHeldExplicitPalette(gpa: Allocator, io: Io, dir: Io.Dir, name: []const u8) ![]u8 {
    try validateOrdinaryResourceLeaf(name);
    return (try readConfiguredWithPromptBoundary(gpa, io, dir, name, Kind.theme.fileLimit(), false, true)).?;
}

const Collector = struct {
    gpa: Allocator,
    io: Io,
    kind: Kind,
    limit: usize,
    remaining: usize = 2 * 1024 * 1024,
    rules: []const Rule = &.{},
    files: std.ArrayList(File) = .empty,

    fn discard(self: *Collector) void {
        for (self.files.items) |file| {
            self.gpa.free(file.path);
            self.gpa.free(file.bytes);
        }
        self.files.deinit(self.gpa);
    }

    fn append(self: *Collector, dir: Io.Dir, base: []const u8, leaf: []const u8, logical: []const u8, optional: bool) !void {
        if (!allowedByRules(self.rules, logical)) return;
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
        const data = try readConfiguredWithPromptBoundary(
            self.gpa,
            self.io,
            dir,
            leaf,
            @min(self.kind.fileLimit(), self.remaining),
            optional,
            self.kind == .prompt,
        );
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

    fn declared(self: *Collector, dir: Io.Dir, base: []const u8, relative: []const u8, logical: []const u8) anyerror!void {
        if (std.mem.indexOfScalar(u8, relative, '/')) |cut| {
            const next = try dir.openDir(self.io, relative[0..cut], .{ .follow_symlinks = false });
            defer next.close(self.io);
            const full = try std.fs.path.join(self.gpa, &.{ base, relative[0..cut] });
            defer self.gpa.free(full);
            return self.declared(next, full, relative[cut + 1 ..], logical);
        }
        const entry = dir.statFile(self.io, relative, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return error.ConfiguredResourceMissing,
            else => return err,
        };
        switch (entry.kind) {
            .file => {
                if (!std.mem.endsWith(u8, relative, self.kind.extension())) return self.kind.invalidPath();
                try self.append(dir, base, relative, logical, false);
            },
            .directory => {
                // Keep the named stat and kind check, including missing or
                // malformed declared items. A fully denied Markdown subtree
                // cannot contribute a leaf and needs no enumeration handle.
                if (self.kind != .theme and deniesWholeDirectory(self.rules, logical)) return;
                var children = try dir.openDir(self.io, relative, .{ .follow_symlinks = false, .iterate = true });
                defer children.close(self.io);
                const full = try std.fs.path.join(self.gpa, &.{ base, relative });
                defer self.gpa.free(full);
                try self.scan(children, full, logical);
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

    // Only scan's already enumerated skill candidates get the same negative
    // basename and immediate-marker-parent keys as automatic discovery.
    fn allowsEnumeratedSkill(self: *const Collector, logical: []const u8, leaf: []const u8) bool {
        if (self.rules.len == 0) return true;
        // This already enumerated child uses Pi's exact exclusion precedence.
        // The directly declared FILE and all other callers keep their rules.
        for (self.rules) |rule| switch (rule) {
            .deny_exact => |path| {
                if (matchesExactRule(path, logical, null)) return false;
            },
            else => {},
        };
        const marker_suffix = "/SKILL.md";
        const parent = if (std.mem.endsWith(u8, logical, marker_suffix))
            logical[0 .. logical.len - marker_suffix.len]
        else
            null;
        return allowedByRuleCandidates(self.rules, logical, null, leaf, parent);
    }

    fn scan(self: *Collector, directory: Io.Dir, base: []const u8, logical_base: []const u8) !void {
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
                const logical = if (self.rules.len == 0) "" else try std.fmt.allocPrint(a, "{s}/{s}/SKILL.md", .{ logical_base, child.name });
                if (!self.allowsEnumeratedSkill(logical, "SKILL.md")) continue;
                const next = try directory.openDir(self.io, child.name, .{ .follow_symlinks = false });
                defer next.close(self.io);
                const full = try std.fs.path.join(a, &.{ base, child.name });
                // Only the conventional leaf is inspected. No recursion,
                // links, executable manifests, or Markdown side files.
                try self.append(next, full, "SKILL.md", logical, true);
            } else {
                const logical = if (self.rules.len == 0) "" else try std.fmt.allocPrint(a, "{s}/{s}", .{ logical_base, child.name });
                if (self.kind == .skill and !self.allowsEnumeratedSkill(logical, child.name)) continue;
                try self.append(directory, base, child.name, logical, false);
            }
        }
    }
};

/// One ordinary settings generation and its already admitted directory.
/// Keep both until all configured resources have been copied into the snapshot.
pub const ScopeSettings = struct {
    io: Io,
    dir: Io.Dir,
    base: []const u8,
    raw: []u8,
    parsed: std.json.Parsed(std.json.Value),

    pub fn open(gpa: Allocator, io: Io, base: []const u8) !?ScopeSettings {
        const dir = Io.Dir.cwd().openDir(io, base, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.SymLinkLoop => return null,
            else => return err,
        };
        var retained = false;
        defer if (!retained) dir.close(io);
        const raw = (try readConfigured(gpa, io, dir, "settings.json", 1024 * 1024, true)) orelse return null;
        errdefer gpa.free(raw);
        const bom = "\xef\xbb\xbf";
        const source = if (std.mem.startsWith(u8, raw, bom)) raw[bom.len..] else raw;
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, source, .{});
        retained = true;
        return .{ .io = io, .dir = dir, .base = base, .raw = raw, .parsed = parsed };
    }

    pub fn deinit(self: ScopeSettings, gpa: Allocator) void {
        self.parsed.deinit();
        gpa.free(self.raw);
        self.dir.close(self.io);
    }

    pub fn files(self: *const ScopeSettings, gpa: Allocator, kind: Kind, budget: usize) ![]File {
        return loadScopeFiles(gpa, self.io, self.dir, self.base, kind, budget, self.parsed.value);
    }

    pub fn themePlan(self: *const ScopeSettings) !?ThemePlan {
        const plan = (try compileScopeFiles(.theme, self.parsed.value)) orelse return null;
        return .{ .scope = plan };
    }

    pub fn promptPlan(self: *const ScopeSettings) !?PromptPlan {
        const plan = (try compileScopeFiles(.prompt, self.parsed.value)) orelse return null;
        return .{ .scope = plan };
    }

    pub fn skillPlan(self: *const ScopeSettings) !?SkillPlan {
        var plan = (try compileScopeFiles(.skill, self.parsed.value)) orelse return null;
        // The conventional plan alone gives exact exclusions final priority.
        var next: usize = 0;
        for (plan.rules[0..plan.rule_count], 0..) |rule, i| {
            if (rule == .deny_exact) continue;
            if (next != i) {
                plan.rules[i] = plan.rules[next];
                plan.rules[next] = rule;
            }
            next += 1;
        }
        return .{ .scope = plan };
    }
};

/// Ordinary files and explicitly named subdirectories in one settings scope.
/// Filters affect only that scope's already-declared ordinary candidates.
pub fn load(gpa: Allocator, io: Io, base: []const u8, kind: Kind, budget: usize) ![]File {
    const scope = (try ScopeSettings.open(gpa, io, base)) orelse return &.{};
    defer scope.deinit(gpa);
    return scope.files(gpa, kind, budget);
}

const ScopeFilePlan = struct {
    roots: [max_configured][]const u8 = undefined,
    root_count: usize = 0,
    rules: [max_configured]Rule = undefined,
    rule_count: usize = 0,

    fn load(self: *const ScopeFilePlan, gpa: Allocator, io: Io, dir: Io.Dir, base: []const u8, kind: Kind, budget: usize) ![]File {
        const limit = @min(max_configured, budget);
        if (self.root_count > limit) return kind.invalidList();
        var collector: Collector = .{ .gpa = gpa, .io = io, .kind = kind, .limit = limit, .rules = self.rules[0..self.rule_count] };
        errdefer collector.discard();
        for (self.roots[0..self.root_count]) |root| try collector.declared(dir, base, root, root);
        return collector.files.toOwnedSlice(gpa);
    }
};

// Existing top-level theme rules, borrowed from one held scope. This can
// narrow an already enumerated conventional file, never name a new source.
pub const ThemePlan = struct {
    scope: ScopeFilePlan,

    pub fn allowsAutomatic(self: *const ThemePlan, leaf: []const u8) bool {
        if (self.scope.rule_count == 0) return true;
        const prefix = "themes/";
        var logical: [Io.Dir.max_path_bytes]u8 = undefined;
        if (leaf.len > logical.len - prefix.len) return true;
        @memcpy(logical[0..prefix.len], prefix);
        @memcpy(logical[prefix.len..][0..leaf.len], leaf);
        return allowedByRules(self.scope.rules[0..self.scope.rule_count], logical[0 .. prefix.len + leaf.len]);
    }

    pub fn files(self: *const ThemePlan, owner: *const ScopeSettings, gpa: Allocator, budget: usize) ![]File {
        return self.scope.load(gpa, owner.io, owner.dir, owner.base, .theme, budget);
    }
};

// A conventional prompt key comes from an already enumerated ordinary name.
pub const PromptPlan = struct {
    scope: ScopeFilePlan,

    pub fn allowsAutomatic(self: *const PromptPlan, leaf: []const u8) bool {
        if (self.scope.rule_count == 0) return true;
        const prefix = "prompts/";
        var logical: [Io.Dir.max_path_bytes]u8 = undefined;
        if (leaf.len > logical.len - prefix.len) return true;
        @memcpy(logical[0..prefix.len], prefix);
        @memcpy(logical[prefix.len..][0..leaf.len], leaf);
        // Only automatic flat prompt candidates have an enumerated basename.
        return allowedByRulesWithBasename(self.scope.rules[0..self.scope.rule_count], logical[0 .. prefix.len + leaf.len], leaf);
    }
};

pub const SkillPlan = struct {
    scope: ScopeFilePlan,

    // Each admitted exact path or pattern is at most 384 bytes.
    pub const RuleStorage = [max_configured][384]u8;

    fn keepRuleBytes(storage: []u8, input: []const u8) []const u8 {
        const kept = storage[0..input.len];
        @memcpy(kept, input);
        return kept;
    }

    // Copy only decisions, never declaration roots or a settings handle.
    pub fn retainRules(self: *const SkillPlan, storage: *RuleStorage) ?SkillPlan {
        const rules = self.scope.rules[0..self.scope.rule_count];
        if (rules.len == 0) return null;
        var retained: SkillPlan = .{ .scope = .{ .rule_count = rules.len } };
        for (rules, storage[0..rules.len], retained.scope.rules[0..rules.len]) |rule, *buffer, *out| {
            out.* = switch (rule) {
                .allow_exact => |path| .{ .allow_exact = keepRuleBytes(buffer, path) },
                .deny_exact => |path| .{ .deny_exact = keepRuleBytes(buffer, path) },
                .deny_pattern => |pattern| copy_pattern: {
                    const prefix = keepRuleBytes(buffer, pattern.prefix);
                    const leaf: ?[]const u8 = if (pattern.leaf) |name|
                        keepRuleBytes(buffer[prefix.len..], name)
                    else
                        null;
                    break :copy_pattern .{ .deny_pattern = .{
                        .prefix = prefix,
                        .leaf = leaf,
                        .descendants = pattern.descendants,
                    } };
                },
            };
        }
        return retained;
    }

    pub fn allowsAutomatic(
        self: *const SkillPlan,
        gpa: Allocator,
        logical: *std.ArrayList(u8),
        root: []const u8,
        path: []const u8,
    ) !bool {
        if (self.scope.rule_count == 0) return true;
        if (path.len <= root.len or !std.mem.startsWith(u8, path, root) or !std.fs.path.isSep(path[root.len])) return false;
        const relative = path[root.len + 1 ..];
        if (relative.len == 0) return false;
        const prefix = "skills/";
        const key_len = prefix.len + relative.len;
        try logical.ensureTotalCapacity(gpa, key_len);
        logical.items.len = key_len;
        @memcpy(logical.items[0..prefix.len], prefix);
        for (logical.items[prefix.len..], relative) |*dest, byte| dest.* = if (std.fs.path.isSep(byte)) '/' else byte;
        // Only an admitted exclusive SKILL.md marker gets a second,
        // pattern-only key for its immediate relative directory.
        const marker_suffix = "/SKILL.md";
        const parent = if (std.mem.endsWith(u8, logical.items, marker_suffix))
            logical.items[0 .. logical.items.len - marker_suffix.len]
        else
            null;
        // Slash-free negative patterns may also name the enumerated file or
        // immediate marker directory basename. Exact skill rules stay paths.
        return allowedByRuleCandidates(self.scope.rules[0..self.scope.rule_count], logical.items, null, portableBasename(logical.items), parent);
    }
};

fn compileScopeFiles(kind: Kind, settings_value: std.json.Value) !?ScopeFilePlan {
    if (settings_value != .object) return error.InvalidSettings;
    const list = settings_value.object.get(kind.key()) orelse return null;
    if (list != .array or list.array.items.len > max_configured) return kind.invalidList();

    var plan: ScopeFilePlan = .{};
    // Validate the whole lexical plan before opening any declared resource.
    for (list.array.items) |item| {
        if (item != .string or item.string.len == 0) return kind.invalidPath();
        const value = item.string;
        switch (value[0]) {
            '!' => {
                plan.rules[plan.rule_count] = .{ .deny_pattern = NameFilter.parse(value[1..]) orelse return kind.invalidPath() };
                plan.rule_count += 1;
            },
            '+', '-' => {
                const path = value[1..];
                if (!pathValid(path, kind.extension())) return kind.invalidPath();
                plan.rules[plan.rule_count] = if (value[0] == '+') .{ .allow_exact = path } else .{ .deny_exact = path };
                plan.rule_count += 1;
            },
            else => {
                if (!pathValid(value, "")) return kind.invalidPath();
                plan.roots[plan.root_count] = value;
                plan.root_count += 1;
            },
        }
    }
    if (kind == .theme or kind == .prompt) {
        // Top-level Pi theme and prompt rules apply exact denials last,
        // irrespective of list position. Skill and package rules are intact.
        var next: usize = 0;
        for (plan.rules[0..plan.rule_count], 0..) |rule, i| {
            if (rule == .deny_exact) continue;
            if (next != i) {
                plan.rules[i] = plan.rules[next];
                plan.rules[next] = rule;
            }
            next += 1;
        }
    }
    return plan;
}

fn loadScopeFiles(gpa: Allocator, io: Io, dir: Io.Dir, base: []const u8, kind: Kind, budget: usize, settings_value: std.json.Value) ![]File {
    const plan = (try compileScopeFiles(kind, settings_value)) orelse return &.{};
    return plan.load(gpa, io, dir, base, kind, budget);
}

test "conventional skill marker parent rules preserve exact file priority" {
    const t = std.testing;
    const first = "{\"skills\":[\"!skills/review\",\"!skills/review-keep\",\"+skills/review-keep/SKILL.md\"," ++
        "\"!skills/review-blocked\",\"-skills/review-blocked/SKILL.md\",\"+skills/review-blocked/SKILL.md\"]}";
    const reversed = "{\"skills\":[\"+skills/review-blocked/SKILL.md\",\"-skills/review-blocked/SKILL.md\"," ++
        "\"!skills/review-blocked\",\"+skills/review-keep/SKILL.md\",\"!skills/review-keep\",\"!skills/review\"]}";
    for ([_][]const u8{ first, reversed }) |input| {
        const raw = try t.allocator.dupe(u8, input);
        defer t.allocator.free(raw);
        const parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, raw, .{});
        defer parsed.deinit();
        const scope: ScopeSettings = .{
            .io = t.io,
            .dir = Io.Dir.cwd(),
            .base = "fixture/.pi",
            .raw = raw,
            .parsed = parsed,
        };
        const plan = (try scope.skillPlan()) orelse return error.TestUnexpectedResult;
        var logical: std.ArrayList(u8) = .empty;
        defer logical.deinit(t.allocator);
        const root = "fixture/.agents/skills";
        try t.expect(!try plan.allowsAutomatic(t.allocator, &logical, root, root ++ "/review/SKILL.md"));
        try t.expect(try plan.allowsAutomatic(t.allocator, &logical, root, root ++ "/review-extra/SKILL.md"));
        try t.expect(try plan.allowsAutomatic(t.allocator, &logical, root, root ++ "/review-keep/SKILL.md"));
        try t.expect(!try plan.allowsAutomatic(t.allocator, &logical, root, root ++ "/review-blocked/SKILL.md"));
        // A folder pattern names the immediate marker parent only; the
        // actual scanner still owns the exclusive marker/nested boundary.
        try t.expect(try plan.allowsAutomatic(t.allocator, &logical, root, root ++ "/review/examples/SKILL.md"));
        try t.expect(try plan.allowsAutomatic(t.allocator, &logical, root, root ++ "/review/ordinary.md"));
        try t.expect(try plan.allowsAutomatic(t.allocator, &logical, root, root ++ "/review.md"));
        try t.expect(!try plan.allowsAutomatic(t.allocator, &logical, root, "fixture/other/review/SKILL.md"));
        // The existing declared and other category matcher has no parent
        // candidate, and exact paths still refer to files only.
        const rules = plan.scope.rules[0..plan.scope.rule_count];
        try t.expect(allowedByRules(rules, "skills/review/SKILL.md"));
        try t.expect(!allowedByRules(rules, "skills/review-blocked/SKILL.md"));
    }
}

test "conventional skill negative basenames preserve path and exact overrides" {
    const t = std.testing;
    const policies = [_][]const u8{
        "{\"skills\":[\"!review\",\"!flat-denied.md\",\"!flat-keep.md\",\"+skills/flat-keep.md\",\"!SKILL.md\",\"+skills/review-extra/SKILL.md\",\"+skills/review/SKILL.md\",\"-skills/review/SKILL.md\",\"!skills/prefixed/SKILL.md\"]}",
        "{\"skills\":[\"!skills/prefixed/SKILL.md\",\"-skills/review/SKILL.md\",\"+skills/review/SKILL.md\",\"+skills/review-extra/SKILL.md\",\"!SKILL.md\",\"+skills/flat-keep.md\",\"!flat-keep.md\",\"!flat-denied.md\",\"!review\"]}",
        "{\"skills\":[\"!review\",\"!flat-denied.md\"]}",
    };
    const root = "fixture/.pi/skills";
    for (policies, 0..) |input, index| {
        const raw = try t.allocator.dupe(u8, input);
        defer t.allocator.free(raw);
        const parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, raw, .{});
        defer parsed.deinit();
        const scope: ScopeSettings = .{
            .io = t.io,
            .dir = Io.Dir.cwd(),
            .base = "fixture/.pi",
            .raw = raw,
            .parsed = parsed,
        };
        const plan = (try scope.skillPlan()) orelse return error.TestUnexpectedResult;
        var logical: std.ArrayList(u8) = .empty;
        defer logical.deinit(t.allocator);
        try t.expect(!try plan.allowsAutomatic(t.allocator, &logical, root, root ++ "/review/SKILL.md"));
        try t.expect(!try plan.allowsAutomatic(t.allocator, &logical, root, root ++ "/nested/review/SKILL.md"));
        try t.expect(try plan.allowsAutomatic(t.allocator, &logical, root, root ++ "/review-extra/SKILL.md"));
        try t.expectEqual(index == 2, try plan.allowsAutomatic(t.allocator, &logical, root, root ++ "/different/SKILL.md"));
        try t.expectEqual(index == 2, try plan.allowsAutomatic(t.allocator, &logical, root, root ++ "/prefixed/SKILL.md"));
        try t.expect(try plan.allowsAutomatic(t.allocator, &logical, root, root ++ "/review.md"));
        try t.expect(try plan.allowsAutomatic(t.allocator, &logical, root, root ++ "/flat-keep.md"));
        try t.expect(!try plan.allowsAutomatic(t.allocator, &logical, root, root ++ "/flat-denied.md"));
        // The conventional scanner, not the pattern matcher, excludes nested
        // examples under an exclusive marker. No parent basename for Markdown.
        try t.expect(try plan.allowsAutomatic(t.allocator, &logical, root, root ++ "/review/example.md"));
        try t.expectEqual(index == 2, try plan.allowsAutomatic(t.allocator, &logical, root, root ++ "/review/examples/SKILL.md"));
        const rules = plan.scope.rules[0..plan.scope.rule_count];
        try t.expect(allowedByRules(rules, "skills/flat-denied.md"));
        try t.expect(allowedByRules(rules, "skills/different/SKILL.md"));
    }
}

test "declared directory skill candidates reuse bounded negative basename and marker parent matching" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const policies = [_][]const u8{
        "{\"skills\":[\"training\",\"!review\",\"!flat-denied.md\",\"!SKILL.md\",\"+training/review-extra/SKILL.md\",\"!training/prefixed\"]}",
        "{\"skills\":[\"training\",\"!training/prefixed\",\"+training/review-extra/SKILL.md\",\"!SKILL.md\",\"!flat-denied.md\",\"!review\"]}",
        "{\"skills\":[\"training\",\"!review\",\"!flat-denied.md\",\"!training/prefixed\"]}",
    };
    for (policies, 0..) |raw, index| {
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
        const plan = (try compileScopeFiles(.skill, parsed)) orelse return error.TestUnexpectedResult;
        const collector: Collector = .{ .gpa = a, .io = t.io, .kind = .skill, .limit = max_configured, .rules = plan.rules[0..plan.rule_count] };
        try t.expect(!collector.allowsEnumeratedSkill("training/review/SKILL.md", "SKILL.md"));
        try t.expect(collector.allowsEnumeratedSkill("training/review-extra/SKILL.md", "SKILL.md"));
        try t.expect(!collector.allowsEnumeratedSkill("training/prefixed/SKILL.md", "SKILL.md"));
        try t.expectEqual(index == 2, collector.allowsEnumeratedSkill("training/ordinary-marker/SKILL.md", "SKILL.md"));
        try t.expectEqual(index == 2, collector.allowsEnumeratedSkill("training/SKILL.md", "SKILL.md"));
        try t.expect(!collector.allowsEnumeratedSkill("training/flat-denied.md", "flat-denied.md"));
        try t.expect(collector.allowsEnumeratedSkill("training/review.md", "review.md"));
        try t.expect(collector.allowsEnumeratedSkill("training/review/ordinary.md", "ordinary.md"));
        // The existing directly declared file lane and other kinds continue
        // to use their literal relative-key matcher, not these extra keys.
        try t.expect(allowedByRules(collector.rules, "explicit/review/SKILL.md"));
        try t.expect(allowedByRules(collector.rules, "training/flat-denied.md"));
    }
}

test "declared skill directory child exact exclusions win in both rule orders" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const policies = [_][]const u8{
        "{\"skills\":[\"training\",\"!SKILL.md\",\"!flat-keep.md\",\"-training/review/SKILL.md\",\"+training/review/SKILL.md\",\"-training/flat-denied.md\",\"+training/flat-denied.md\",\"+training/review-extra/SKILL.md\",\"+training/flat-keep.md\"]}",
        "{\"skills\":[\"training\",\"+training/flat-keep.md\",\"+training/review-extra/SKILL.md\",\"+training/flat-denied.md\",\"-training/flat-denied.md\",\"+training/review/SKILL.md\",\"-training/review/SKILL.md\",\"!flat-keep.md\",\"!SKILL.md\"]}",
    };
    for (policies, 0..) |raw, index| {
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
        const plan = (try compileScopeFiles(.skill, parsed)) orelse return error.TestUnexpectedResult;
        const collector: Collector = .{ .gpa = a, .io = t.io, .kind = .skill, .limit = max_configured, .rules = plan.rules[0..plan.rule_count] };
        try t.expect(!collector.allowsEnumeratedSkill("training/review/SKILL.md", "SKILL.md"));
        try t.expect(!collector.allowsEnumeratedSkill("training/flat-denied.md", "flat-denied.md"));
        try t.expect(collector.allowsEnumeratedSkill("training/review-extra/SKILL.md", "SKILL.md"));
        try t.expect(collector.allowsEnumeratedSkill("training/flat-keep.md", "flat-keep.md"));
        try t.expect(collector.allowsEnumeratedSkill("training/ordinary.md", "ordinary.md"));
        try t.expect(!collector.allowsEnumeratedSkill("training/other-marker/SKILL.md", "SKILL.md"));
        // The old relative-only matcher used by directly declared FILEs
        // deliberately retains its existing order-sensitive decision.
        try t.expectEqual(index == 0, allowedByRules(collector.rules, "training/review/SKILL.md"));
        try t.expectEqual(index == 0, allowedByRules(collector.rules, "training/flat-denied.md"));
    }
}

test "retained conventional skill rules own only the validated decisions" {
    const t = std.testing;
    const input = "{\"skills\":[\"skills/declared.md\",\"!skills/**/SKILL.md\"," ++
        "\"+skills/kept/SKILL.md\",\"+skills/blocked/SKILL.md\",\"-skills/blocked/SKILL.md\",\"!skills/ignored/**\"]}";
    var raw: [input.len]u8 = undefined;
    @memcpy(&raw, input);
    var owned: SkillPlan.RuleStorage = undefined;
    const retained = capture: {
        const parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, &raw, .{});
        defer parsed.deinit();
        const scope: ScopeSettings = .{
            .io = t.io,
            .dir = Io.Dir.cwd(),
            .base = "fixture/.pi",
            .raw = &raw,
            .parsed = parsed,
        };
        const plan = (try scope.skillPlan()) orelse return error.TestUnexpectedResult;
        try t.expectEqual(@as(usize, 1), plan.scope.root_count);
        break :capture plan.retainRules(&owned) orelse return error.TestUnexpectedResult;
    };
    @memset(&raw, 'x');
    try t.expectEqual(@as(usize, 0), retained.scope.root_count);
    try t.expectEqual(@as(usize, 5), retained.scope.rule_count);
    const Bounds = struct {
        fn check(storage: *const SkillPlan.RuleStorage, bytes: []const u8) !void {
            const start = @intFromPtr(storage);
            const address = @intFromPtr(bytes.ptr);
            try std.testing.expect(address >= start and address <= start + @sizeOf(SkillPlan.RuleStorage) - bytes.len);
        }
    };
    for (retained.scope.rules[0..retained.scope.rule_count]) |rule| switch (rule) {
        .allow_exact, .deny_exact => |path| try Bounds.check(&owned, path),
        .deny_pattern => |pattern| {
            try Bounds.check(&owned, pattern.prefix);
            if (pattern.leaf) |leaf| try Bounds.check(&owned, leaf);
        },
    };

    const root = "fixture/.agents/skills";
    var logical: std.ArrayList(u8) = .empty;
    defer logical.deinit(t.allocator);
    try t.expect(try retained.allowsAutomatic(t.allocator, &logical, root, root ++ "/kept/SKILL.md"));
    try t.expect(!try retained.allowsAutomatic(t.allocator, &logical, root, root ++ "/blocked/SKILL.md"));
    try t.expect(!try retained.allowsAutomatic(t.allocator, &logical, root, root ++ "/pattern-only/SKILL.md"));
    try t.expect(!try retained.allowsAutomatic(t.allocator, &logical, root, root ++ "/ignored/example.md"));
    try t.expect(try retained.allowsAutomatic(t.allocator, &logical, root, root ++ "/other.md"));
    try t.expect(!try retained.allowsAutomatic(t.allocator, &logical, root, "fixture/.agents/other/kept/SKILL.md"));
}

test "conventional prompt basename filters preserve exact denial and declared paths" {
    const t = std.testing;
    const first = "{\"prompts\":[\"notes/declared.md\",\"!drop*.md\",\"+drop-keep.md\"," ++
        "\"-drop-final.md\",\"+prompts/drop-final.md\",\"-prompts/drop-prefixed.md\",\"+drop-prefixed.md\"," ++
        "\"-bare-only.md\",\"!prompts/path-*.md\",\"+path-keep.md\",\"!notes/*.md\",\"!prompts/**/legacy-*.md\"]}";
    const reversed = "{\"prompts\":[\"!prompts/**/legacy-*.md\",\"!notes/*.md\",\"+path-keep.md\"," ++
        "\"!prompts/path-*.md\",\"-bare-only.md\",\"+drop-prefixed.md\",\"-prompts/drop-prefixed.md\"," ++
        "\"+prompts/drop-final.md\",\"-drop-final.md\",\"+drop-keep.md\",\"!drop*.md\",\"notes/declared.md\"]}";
    for ([_][]const u8{ first, reversed }) |input| {
        const parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, input, .{});
        defer parsed.deinit();
        const plan: PromptPlan = .{ .scope = (try compileScopeFiles(.prompt, parsed.value)) orelse return error.TestUnexpectedResult };
        try t.expectEqual(@as(usize, 1), plan.scope.root_count);
        try t.expectEqualStrings("notes/declared.md", plan.scope.roots[0]);

        try t.expect(!plan.allowsAutomatic("drop-one.md"));
        try t.expect(plan.allowsAutomatic("drop-keep.md"));
        try t.expect(!plan.allowsAutomatic("drop-final.md"));
        try t.expect(!plan.allowsAutomatic("drop-prefixed.md"));
        try t.expect(!plan.allowsAutomatic("bare-only.md"));
        try t.expect(!plan.allowsAutomatic("path-other.md"));
        try t.expect(plan.allowsAutomatic("path-keep.md"));
        try t.expect(!plan.allowsAutomatic("legacy-one.md"));
        try t.expect(plan.allowsAutomatic("outside.md"));

        // The old declared/path-only matcher is not given a basename.
        const rules = plan.scope.rules[0..plan.scope.rule_count];
        try t.expect(allowedByRules(rules, "prompts/drop-one.md"));
        try t.expect(allowedByRules(rules, "prompts/bare-only.md"));
        try t.expect(!allowedByRules(rules, "prompts/path-other.md"));
        try t.expect(!allowedByRules(rules, "notes/declared.md"));
        try t.expect(allowedByRules(rules, "unrelated/drop-one.md"));
    }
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

test "compiled resource name filters do not expand declared roots" {
    const t = std.testing;
    for ([_][]const u8{ "notes/*.md", "notes/rev?ew*.md", "skills/review/SKILL.md", "*.json", "**", "notes/**", "**/*.md", "notes/**/*.md" }) |pattern| {
        try t.expect(NameFilter.parse(pattern) != null);
    }
    for ([_][]const u8{ "", "/notes/*.md", "./notes/*.md", "../*.md", "notes/*/a.md", "a//*.md", "x\\*.md", "?.md.", "a[bc].md", "a{b,c}.md", "a**.md", "notes/**/deep/a.md", "notes/**/**", "notes/**/" }) |pattern| {
        try t.expect(NameFilter.parse(pattern) == null);
    }
    try t.expect(NameFilter.parse("notes/rev?e*.md").?.matches("notes/review.md"));
    try t.expect(NameFilter.parse("notes/*.md").?.matches("notes/a.md"));
    try t.expect(!NameFilter.parse("notes/*.md").?.matches("notes/nested/a.md"));
    try t.expect(!NameFilter.parse("notes/*.md").?.matches("a.md"));
    try t.expect(!NameFilter.parse("note?.md").?.matches("note.md"));
    try t.expect(!NameFilter.parse("notes/a*.md").?.matches("notes/other.md"));
    try t.expect(NameFilter.parse("notes/**").?.matches("notes/nested/a.md"));
    try t.expect(!NameFilter.parse("notes/**").?.matches("notes-old/nested/a.md"));
    try t.expect(!NameFilter.parse("notes/**").?.matches("notes"));
    try t.expect(NameFilter.parse("notes/**/*.md").?.matches("notes/a.md"));
    try t.expect(NameFilter.parse("notes/**/*.md").?.matches("notes/nested/a.md"));
    try t.expect(!NameFilter.parse("notes/**/*.md").?.matches("notes/nested/a.json"));

    const plan: []const Rule = &.{
        .{ .allow_exact = "notes/a.md" },
        .{ .deny_pattern = NameFilter.parse("notes/**/*.md").? },
        .{ .deny_exact = "notes/b.md" },
    };
    try t.expect(allowedByRules(plan, "notes/a.md"));
    try t.expect(!allowedByRules(plan, "notes/b.md"));
    try t.expect(!allowedByRules(plan, "notes/deep/c.md"));
    try t.expect(allowedByRules(plan, "separate/c.md"));
    try t.expect(!allowedByRules(&.{
        .{ .allow_exact = "notes/a.md" },
        .{ .deny_exact = "notes/a.md" },
    }, "notes/a.md"));
}

test "settings resource filters run before reads and do not grant new discovery" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    try tmp.dir.createDirPath(io, "notes/nested");
    try tmp.dir.createDirPath(io, "palettes");
    try tmp.dir.createDirPath(io, "skills/review");
    try tmp.dir.createDirPath(io, "skills/skip");
    const oversized = try t.allocator.alloc(u8, Kind.prompt.fileLimit() + 1);
    defer t.allocator.free(oversized);
    @memset(oversized, 'x');
    try tmp.dir.writeFile(io, .{ .sub_path = "notes/hidden.md", .data = oversized });
    for ([_][]const u8{
        "notes/kept.md",        "notes/nested/extra.md", "unlisted.md",
        "palettes/on.json",     "palettes/off.json",     "skills/review/SKILL.md",
        "skills/skip/SKILL.md",
    }) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = name });
    try tmp.dir.writeFile(io, .{
        .sub_path = "settings.json",
        .data = "{\"prompts\":[\"notes\",\"!notes/*.md\",\"+notes/kept.md\",\"+notes/nested/extra.md\",\"+unlisted.md\"]," ++
            "\"themes\":[\"palettes\",\"-palettes/off.json\"],\"skills\":[\"skills\",\"!skills/skip/*.md\"]}",
    });
    const prompts = try load(t.allocator, io, root, .prompt, 1);
    defer deinit(t.allocator, prompts);
    try t.expectEqual(@as(usize, 1), prompts.len);
    try t.expectEqualStrings("notes/kept.md", prompts[0].bytes);
    const themes = try load(t.allocator, io, root, .theme, 1);
    defer deinit(t.allocator, themes);
    try t.expectEqual(@as(usize, 1), themes.len);
    try t.expectEqualStrings("palettes/on.json", themes[0].bytes);
    const skills = try load(t.allocator, io, root, .skill, 1);
    defer deinit(t.allocator, skills);
    try t.expectEqual(@as(usize, 1), skills.len);
    try t.expectEqualStrings("skills/review/SKILL.md", skills[0].bytes);
    try tmp.dir.writeFile(io, .{
        .sub_path = "settings.json",
        .data = "{\"prompts\":[\"notes\",\"notes/nested/extra.md\",\"!**/*.md\",\"+notes/nested/extra.md\"]}",
    });
    const admitted_exact = try load(t.allocator, io, root, .prompt, 2);
    defer deinit(t.allocator, admitted_exact);
    try t.expectEqual(@as(usize, 1), admitted_exact.len);
    try t.expectEqualStrings("notes/nested/extra.md", admitted_exact[0].bytes);
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"prompts\":[\"notes\",\"!notes/*/*\"]}" });
    try t.expectError(error.InvalidConfiguredPromptPath, load(t.allocator, io, root, .prompt, 4));
}

test "configured prompts retain exact byte budgets without opening denied members" {
    const t = std.testing;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(plain, &path_buf)];
    try tmp.dir.createDirPath(plain, "notes");

    const Probe = struct {
        var stats: [2]usize = .{ 0, 0 };
        var opens: [2]usize = .{ 0, 0 };

        fn clear() void {
            stats = .{ 0, 0 };
            opens = .{ 0, 0 };
        }

        fn index(path: []const u8) ?usize {
            if (std.mem.eql(u8, path, "a-exact.md")) return 0;
            if (std.mem.eql(u8, path, "h-denied.md")) return 1;
            return null;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (index(path)) |i| stats[i] += 1;
            return std.testing.io.vtable.dirStatFile(userdata, dir, path, opts);
        }

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (index(path)) |i| opens[i] += 1;
            return std.testing.io.vtable.dirOpenFile(userdata, dir, path, opts);
        }
    };
    Probe.clear();
    defer Probe.clear();
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.open;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };

    const cap = Kind.prompt.fileLimit();
    try t.expectEqual(@as(usize, 524288), cap);
    const body = try t.allocator.alloc(u8, cap + 1);
    defer t.allocator.free(body);
    @memset(body, 'p');
    const files = [_]struct { leaf: []const u8, bytes: []const u8 }{
        .{ .leaf = "a-exact.md", .bytes = body[0..cap] },
        .{ .leaf = "b-exact.md", .bytes = body[0..cap] },
        .{ .leaf = "c-exact.md", .bytes = body[0..cap] },
        .{ .leaf = "d-under.md", .bytes = body[0 .. cap - 1] },
        .{ .leaf = "e-tail.md", .bytes = "z" },
    };
    for (files) |file| {
        const path = try std.fs.path.join(t.allocator, &.{ "notes", file.leaf });
        defer t.allocator.free(path);
        try tmp.dir.writeFile(plain, .{ .sub_path = path, .data = file.bytes });
    }
    try tmp.dir.writeFile(plain, .{ .sub_path = "notes/h-denied.md", .data = body });

    const palette_body = try t.allocator.alloc(u8, Kind.theme.fileLimit());
    defer t.allocator.free(palette_body);
    @memset(palette_body, ' ');
    @memcpy(palette_body[0..2], "{}");
    try tmp.dir.writeFile(plain, .{ .sub_path = "palette.json", .data = palette_body });
    const settings =
        \\{"prompts":["notes","-notes/h-denied.md"],"skills":["notes/a-exact.md"],"themes":["palette.json"]}
    ;
    try tmp.dir.writeFile(plain, .{ .sub_path = "settings.json", .data = settings });
    {
        const got = try load(t.allocator, io, root, .prompt, files.len);
        defer deinit(t.allocator, got);
        try t.expectEqual(files.len, got.len);
        var total_bytes: usize = 0;
        for (got, files) |actual, expected| {
            try t.expectEqualStrings(expected.leaf, std.fs.path.basename(actual.path));
            try t.expect(std.mem.eql(u8, expected.bytes, actual.bytes));
            total_bytes += actual.bytes.len;
        }
        // The last one-byte file exactly consumes the narrower remaining budget.
        try t.expectEqual(@as(usize, 2 * 1024 * 1024), total_bytes);
        try t.expect(Probe.stats[0] > 0 and Probe.opens[0] > 0);
        try t.expectEqual(@as(usize, 0), Probe.stats[1]);
        try t.expectEqual(@as(usize, 0), Probe.opens[1]);
    }
    try t.expectError(error.StreamTooLong, load(t.allocator, io, root, .skill, 1));
    try t.expectError(error.StreamTooLong, load(t.allocator, io, root, .theme, 1));
    try t.expectError(error.StreamTooLong, readOrdinaryChild(t.allocator, io, tmp.dir, "palette.json", palette_body.len, false));

    try tmp.dir.writeFile(plain, .{ .sub_path = "notes/e-tail.md", .data = "zz" });
    try t.expectError(error.ConfiguredResourceTooLarge, load(t.allocator, io, root, .prompt, files.len));

    Probe.clear();
    try tmp.dir.writeFile(plain, .{ .sub_path = "settings.json", .data = "{\"prompts\":[\"notes/h-denied.md\"]}" });
    try t.expectError(error.ConfiguredResourceTooLarge, load(t.allocator, io, root, .prompt, 1));
    try t.expect(Probe.stats[1] > 0 and Probe.opens[1] > 0);
}

test "ordinary discovery reads only one named child through an admitted handle" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "ordinary");
    try tmp.dir.writeFile(io, .{ .sub_path = "ordinary/here.md", .data = "ordinary approved fixture" });
    const dir = try tmp.dir.openDir(io, "ordinary", .{ .follow_symlinks = false });
    defer dir.close(io);
    const bytes = (try readOrdinaryChild(t.allocator, io, dir, "here.md", 64, false)).?;
    defer t.allocator.free(bytes);
    try t.expectEqualStrings("ordinary approved fixture", bytes);
    try t.expect((try readOrdinaryChild(t.allocator, io, dir, "missing.md", 64, true)) == null);
    try t.expectError(error.ConfiguredResourceMissing, readOrdinaryChild(t.allocator, io, dir, "missing.md", 64, false));
    try t.expectError(error.ConfiguredResourceTooLarge, readOrdinaryChild(t.allocator, io, dir, "here.md", 2, false));
    for ([_][]const u8{ "", ".", "..", "a/b.md", "a\\b.md", "a:b.md", "a\x00b.md" }) |name| {
        try t.expectError(error.ExpectedOrdinaryResourceLeaf, readOrdinaryChild(t.allocator, io, dir, name, 64, false));
    }
}

test "configured theme paths use exact JSON files and no patterns" {
    const t = std.testing;
    try t.expect(pathValid("theming/palette.json", ".json"));
    try t.expect(!pathValid("theming/palette.json", ".md"));
    try t.expect(!pathValid("theming/palette.md", ".json"));
    try t.expect(!pathValid("theming/*.json", ".json"));
}

test "configured Markdown directory denial requires purely recursive full coverage" {
    const t = std.testing;
    const exact: Rule = .{ .deny_pattern = NameFilter.parse("chosen/**") orelse return error.TestUnexpectedResult };
    const global: Rule = .{ .deny_pattern = NameFilter.parse("**") orelse return error.TestUnexpectedResult };
    const disjoint: Rule = .{ .deny_pattern = NameFilter.parse("other/**") orelse return error.TestUnexpectedResult };
    const partial: Rule = .{ .deny_pattern = NameFilter.parse("chosen/**/note-*.md") orelse return error.TestUnexpectedResult };
    try t.expect(deniesWholeDirectory(&.{exact}, "chosen"));
    try t.expect(deniesWholeDirectory(&.{ disjoint, exact }, "chosen/nested"));
    try t.expect(deniesWholeDirectory(&.{global}, "chosen"));
    try t.expect(!deniesWholeDirectory(&.{exact}, "chosen-sibling"));
    try t.expect(!deniesWholeDirectory(&.{partial}, "chosen"));
    try t.expect(!deniesWholeDirectory(&.{ partial, exact }, "chosen"));
    try t.expect(!deniesWholeDirectory(&.{ exact, .{ .allow_exact = "chosen/leaf.md" } }, "chosen"));
    try t.expect(!deniesWholeDirectory(&.{ exact, .{ .deny_exact = "chosen/leaf.md" } }, "chosen"));
    try t.expect(!deniesWholeDirectory(&.{}, "chosen"));
    try t.expectEqual(@import("builtin").os.tag == .windows, deniesWholeDirectory(&.{exact}, "Chosen"));
}
