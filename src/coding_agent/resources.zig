//! One immutable snapshot for the CLI, REPL and RPC. Rebuild *before* swapping
//! on /reload: a malformed file must not discard the last working configuration.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const context = @import("context.zig");
const configured_files = @import("configured_files.zig");
const queue_profile = @import("queue_profile.zig");
const markdown = @import("markdown.zig");
const grapheme = @import("../tui/grapheme.zig");
const prompts = @import("prompts.zig");
const skills = @import("skills.zig");
const packages = @import("packages.zig");
const package_selection = @import("package_selection.zig");
const system = @import("system_prompt.zig");

pub const Options = struct {
    trusted: bool = false,
    no_context_files: bool = false,
    no_skills: bool = false,
    skill_reader: ?skills.Reader = null,
    no_prompt_templates: bool = false,
    project_package_member_filters: bool = false,
    project_package_palette_filters: bool = false,
    prefer_configured_resources: bool = false,
    skill_args: []const []const u8 = &.{},
    template_args: []const []const u8 = &.{},
    system_prompt: ?[]const u8 = null,
    append_system: []const []const u8 = &.{},
    no_default_append_system_prompt: bool = false,
};
pub const thinking_levels = [_][]const u8{ "off", "minimal", "low", "medium", "high", "xhigh", "max" };
pub fn thinkingLevel(level: []const u8) ![]const u8 {
    for (thinking_levels) |valid| if (eq(valid, level)) return valid;
    return error.InvalidThinkingLevel;
}

const SourceInfo = struct {
    path: []const u8,
    source: []const u8,
    scope: []const u8,
    origin: []const u8 = "top-level",
    baseDir: ?[]const u8 = null,
};
pub const Command = struct {
    name: []const u8,
    description: []const u8,
    argumentHint: ?[]const u8 = null,
    source: []const u8,
    sourceInfo: SourceInfo,
};
fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn pathArg(arg: []const u8) bool {
    return std.mem.endsWith(u8, arg, ".md") or std.mem.indexOfAny(u8, arg, "/\\") != null or std.fs.path.isAbsolute(arg) or eq(arg, ".");
}
// Only the two admitted leading-dot spellings share a comparison key.
// Loading still uses the original input and the existing owned path reader.
fn markedPromptComparisonKey(arg: []const u8) []const u8 {
    if (std.mem.startsWith(u8, arg, "././") and configured_files.isPortableRelativePath(arg[4..])) return arg[2..];
    return arg;
}
// This key retains the full portable relative file spelling. It is
// remembered separately, only after the held loader proves a regular file.
fn markedPromptRegularFileKey(arg: []const u8) ?[]const u8 {
    const leaf = if (std.mem.startsWith(u8, arg, "././"))
        arg[4..]
    else if (std.mem.startsWith(u8, arg, "./"))
        arg[2..]
    else
        arg;
    if (!std.mem.endsWith(u8, leaf, ".md") or !configured_files.isPortableRelativePath(leaf)) return null;
    return leaf;
}
const ExplicitParts = struct {
    parts: [32][]const u8 = undefined,
    len: usize = 0,
};

/// New kind detection is restricted to literal portable descendants of the
/// already admitted CWD. These are spelling checks, not realpath probes.
/// A spelling outside this cohort never gains an additional filesystem lookup.
fn ownedExplicitParts(cwd: []const u8, arg: []const u8) ?ExplicitParts {
    const path = std.fs.path;
    const windows = @import("builtin").os.tag == .windows;
    if (!path.isAbsolute(cwd) or arg.len == 0 or arg.len > 4096) return null;
    if (windows and (cwd.len < 3 or !std.ascii.isAlphabetic(cwd[0]) or cwd[1] != ':' or !path.isSep(cwd[2]))) return null;
    var relative = arg;
    if (path.isAbsolute(arg)) {
        if (arg.len < cwd.len) return null;
        for (arg[0..cwd.len], cwd) |left, right| {
            if (path.isSep(left) and path.isSep(right)) continue;
            const same = if (windows) std.ascii.toLower(left) == std.ascii.toLower(right) else left == right;
            if (!same) return null;
        }
        if (arg.len > cwd.len and !path.isSep(arg[cwd.len]) and !path.isSep(cwd[cwd.len - 1])) return null;
        relative = arg[cwd.len..];
    } else if (path.isSep(arg[0])) return null;

    var result: ExplicitParts = .{};
    var chunks = std.mem.tokenizeAny(u8, relative, if (windows) "/\\" else "/");
    while (chunks.next()) |part| {
        if (eq(part, ".")) continue;
        if (eq(part, "..") or result.len == result.parts.len) return null;
        const visible = if (part[0] == '.') part[1..] else part;
        if (!configured_files.isPortableRelativePath(visible)) return null;
        result.parts[result.len] = part;
        result.len += 1;
    }
    return result;
}

pub const max_commands = 512;
pub const builtins = [_][]const u8{ "help", "mcp", "theme", "paste", "send", "cancel", "attach", "follow-up", "cycle-model", "models", "scoped-models", "?", "quit", "exit", "session", "new", "name", "model", "context", "compact", "export", "export-jsonl", "backup", "import", "import-copy", "fork", "clone", "tree", "tree-preview", "tree-summary", "label", "labels", "reload", "hotkeys", "tool-output", "changelog", "copy", "login", "logout", "settings", "trust", "resume", "commands", "thinking" };
fn reserved(name: []const u8) bool {
    for (builtins) |builtin| if (eq(name, builtin)) return true;
    // Never reinterpret upstream-only local actions as provider prompts.
    if (eq(name, "share") or eq(name, "bug")) return true;
    return std.mem.startsWith(u8, name, "skill:");
}

fn validPromptCommandName(name: []const u8) bool {
    return !reserved(name) and name.len != 0 and prompts.nameLength(name) == name.len;
}

// Source tags describe an already admitted and validated Markdown item. They
// never resolve a path, change project trust, or make a denied item eligible.
const ResourceSource = union(enum) {
    temporary,
    configured_project,
    conventional_project,
    configured_profile,
    conventional_profile,
    project_package: struct { name: []const u8, held_base: ?[]const u8 = null },
    profile_package: []const u8,

    fn rank(self: ResourceSource) u8 {
        return switch (self) {
            .temporary => 6,
            .configured_project => 5,
            .conventional_project => 4,
            .configured_profile => 3,
            .conventional_profile => 2,
            .project_package, .profile_package => 1,
        };
    }

    fn scopeName(self: ResourceSource) []const u8 {
        return switch (self) {
            .temporary => "temporary",
            .configured_project, .conventional_project, .project_package => "project",
            .configured_profile, .conventional_profile, .profile_package => "user",
        };
    }

    fn packageName(self: ResourceSource) ?[]const u8 {
        return switch (self) {
            .project_package => |pkg| pkg.name,
            .profile_package => |name| name,
            else => null,
        };
    }

    fn baseDir(self: ResourceSource, file: []const u8) ?[]const u8 {
        if (self == .project_package) {
            if (self.project_package.held_base) |base| return base;
        }
        return std.fs.path.dirname(file);
    }
};

const command_description_limit = 4096;

fn describeCommand(a: Allocator, doc: markdown.Document) ![]const u8 {
    // The snapshot arena owns the whole original allocation, even if the
    // command catalog uses a shorter slice.
    const clipped = try doc.describe(a, command_description_limit);
    const raw = doc.description;
    const cut = clipped.len;
    if (doc.style != .plain or cut == 0 or raw.len <= command_description_limit) return clipped;
    if (raw[cut - 1] < 0x80 and raw[cut] < 0x80) return clipped;

    // Decide this boundary using exactly one complete following scalar, not
    // the remainder of the description. Fall back to the original bytes on
    // any invalid witness.
    const next_len = std.unicode.utf8ByteSequenceLength(raw[cut]) catch return clipped;
    if (next_len > raw.len - cut) return clipped;
    const witness = raw[0 .. cut + next_len];
    if (!std.unicode.utf8ValidateSlice(witness) or grapheme.boundary(witness, cut)) return clipped;
    return clipped[0..grapheme.previous(witness, cut)];
}

// Recognize only unambiguous plain booleans, nulls and canonical decimal
// integers; the limited Markdown parser does not interpret YAML in general.
fn unambiguousPlainNonString(scalar: []const u8) bool {
    if (scalar.len == 0) return false;
    for ([_][]const u8{ "true", "True", "TRUE", "false", "False", "FALSE", "null", "Null", "NULL", "~" }) |value| {
        if (eq(scalar, value)) return true;
    }
    const digits = if (scalar[0] == '+' or scalar[0] == '-') scalar[1..] else scalar;
    if (digits.len == 0 or (digits.len > 1 and digits[0] == '0')) return false;
    for (digits) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

fn catalogArgumentHint(doc: markdown.Document, is_skill: bool) ?[]const u8 {
    const hint = doc.argument_hint orelse return null;
    if (hint.len > 512) return null;
    if (!is_skill and !doc.argument_hint_quoted and unambiguousPlainNonString(hint)) return null;
    return hint;
}

const Candidate = struct {
    const Payload = union(enum) { skill: skills.Skill, prompt: prompts.PromptTemplate };

    source: ResourceSource,
    payload: Payload,
    configured_prompt_rank: u8 = 0,

    fn name(self: Candidate) []const u8 {
        return switch (self.payload) {
            inline else => |item| item.name,
        };
    }

    fn path(self: Candidate) []const u8 {
        return switch (self.payload) {
            inline else => |item| item.path,
        };
    }

    fn command(self: Candidate, a: Allocator) !Command {
        const is_skill = self.payload == .skill;
        const label = if (is_skill) try std.mem.concat(a, u8, &.{ "skill:", self.name() }) else self.name();
        const content = switch (self.payload) {
            inline else => |item| item.content,
        };
        var doc = if (is_skill) markdown.parse(content) else try markdown.parsePrompt(a, content);
        if (!is_skill and doc.has_description and doc.style == .plain and
            !doc.description_quoted and unambiguousPlainNonString(doc.description))
        {
            doc.description = markdown.firstBodyDescription(doc.body) orelse "";
            doc.has_description = false;
        }
        const file = self.path();
        const package = self.source.packageName();
        return .{
            .name = label,
            .description = if (is_skill and !doc.has_description) "" else try describeCommand(a, doc),
            .argumentHint = catalogArgumentHint(doc, is_skill),
            .source = if (is_skill) "skill" else "prompt",
            .sourceInfo = .{
                .path = file,
                .source = package orelse if (self.source == .temporary) "cli" else "local",
                .scope = self.source.scopeName(),
                .origin = if (package != null) "package" else "top-level",
                .baseDir = self.source.baseDir(file),
            },
        };
    }
};

const SelectionPlan = struct {
    // One bounded slot owns the payload and its provenance. A better ranked
    // collision replaces that whole slot without moving its catalog position.
    slots: std.ArrayList(Candidate) = .empty,

    fn accept(self: *SelectionPlan, a: Allocator, incoming: Candidate, prefer_configured: bool) !void {
        for (self.slots.items) |*current| {
            if ((current.payload == .skill) != (incoming.payload == .skill) or !eq(current.name(), incoming.name())) continue;
            if (!prefer_configured) return;
            // Preserve the first attribution when a literal file is seen
            // through two lanes. No case folding or filesystem alias probes.
            if (eq(current.path(), incoming.path())) {
                const configured_prompt = incoming.payload == .prompt and
                    (incoming.source == .configured_project or incoming.source == .configured_profile);
                if (configured_prompt) current.configured_prompt_rank = @max(current.configured_prompt_rank, incoming.source.rank());
            } else if (incoming.source.rank() > @max(current.source.rank(), current.configured_prompt_rank)) {
                current.* = incoming;
            }
            return;
        }
        if (self.slots.items.len >= max_commands) return error.TooManyResources;
        try self.slots.append(a, incoming);
    }

    const Projection = struct {
        commands: []const Command,
        templates: []const prompts.PromptTemplate,
        found: []const skills.Skill,
    };

    fn project(self: SelectionPlan, a: Allocator) !Projection {
        var skill_count: usize = 0;
        for (self.slots.items) |slot| {
            if (slot.payload == .skill) skill_count += 1;
        }
        const commands = try a.alloc(Command, self.slots.items.len);
        const found = try a.alloc(skills.Skill, skill_count);
        const templates = try a.alloc(prompts.PromptTemplate, self.slots.items.len - skill_count);
        var si: usize = 0;
        var pi: usize = 0;
        for (self.slots.items, commands) |slot, *command| {
            command.* = try slot.command(a);
            switch (slot.payload) {
                .skill => |item| {
                    found[si] = item;
                    si += 1;
                },
                .prompt => |item| {
                    templates[pi] = item;
                    pi += 1;
                },
            }
        }
        return .{ .commands = commands, .templates = templates, .found = found };
    }
};

const Inventory = struct {
    a: Allocator,
    io: Io,
    opts: Options,
    selection: SelectionPlan = .{},
    package_filter: ?packages.Package = null,
    named_skills: std.ArrayList([]const u8) = .empty,
    bare_template_paths: std.ArrayList([]const u8) = .empty,
    capture_owner_modes: bool = false,
    owner_modes: ?queue_profile.Modes = null,

    fn add(self: *Inventory, item: anytype, source: ResourceSource) !void {
        const is_skill = @TypeOf(item) == skills.Skill;
        if (source.packageName() != null) {
            if (self.package_filter) |filter| {
                if (!filter.includesFile(if (is_skill) .skills else .prompts, item.path)) return;
            }
        }
        if (!is_skill and !validPromptCommandName(item.name)) return;
        if (is_skill and source != .temporary and self.named_skills.items.len != 0) {
            for (self.named_skills.items) |name| {
                if (eq(name, item.name)) break;
            } else return;
        }
        const payload: Candidate.Payload = if (is_skill) .{ .skill = item } else .{ .prompt = item };
        try self.selection.accept(self.a, .{ .source = source, .payload = payload }, self.opts.prefer_configured_resources);
    }

    fn scan(self: *Inventory, dir: []const u8, source: ResourceSource, comptime skill: bool) !void {
        _ = try self.scanExplicitPresence(dir, source, skill);
    }

    // Only the legacy explicit directory lane consumes this result. A valid
    // duplicate still counts as admitted even if it adds no catalog slot.
    fn scanExplicitPresence(self: *Inventory, dir: []const u8, source: ResourceSource, comptime skill: bool) !bool {
        return self.scanWithConventionalPlan(dir, source, skill, null);
    }

    fn scanWithConventionalPlan(
        self: *Inventory,
        dir: []const u8,
        source: ResourceSource,
        comptime skill: bool,
        conventional: ?configured_files.MemberGate.ConventionalPrompts,
    ) !bool {
        const gate: ?configured_files.MemberGate = if (source.packageName() != null and self.package_filter != null) .{
            .context = self,
            .allowsFn = struct {
                fn check(opaque_context: *const anyopaque, path: []const u8) bool {
                    const inventory: *const Inventory = @ptrCast(@alignCast(opaque_context));
                    const row = inventory.package_filter orelse return false;
                    return row.includesFile(if (skill) .skills else .prompts, path);
                }
            }.check,
        } else null;
        if (skill) {
            var entries: std.ArrayList(skills.Skill) = .empty;
            try skills.scanFilteredDir(self.a, self.io, dir, &entries, gate);
            for (entries.items) |item| try self.add(item, source);
            return source == .temporary and entries.items.len != 0;
        }
        var entries: std.ArrayList(prompts.PromptTemplate) = .empty;
        const prompt_gate = if (conventional) |policy| policy.attach(gate) else gate;
        try prompts.scanFilteredDir(self.a, self.io, dir, &entries, prompt_gate);
        try self.addTemplates(entries.items, source);
        if (source == .temporary) {
            for (entries.items) |item| {
                if (validPromptCommandName(item.name)) return true;
            }
        }
        return false;
    }

    fn addTemplates(self: *Inventory, entries: []prompts.PromptTemplate, source: ResourceSource) !void {
        std.mem.sort(prompts.PromptTemplate, entries, {}, struct {
            fn lt(_: void, a: prompts.PromptTemplate, b: prompts.PromptTemplate) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.lt);
        for (entries) |item| try self.add(item, source);
    }

    const ConventionalPromptScope = struct {
        a: Allocator,
        io: Io,
        base: ?[]const u8,
        attempted: bool = false,
        settings: ?configured_files.ScopeSettings = null,
        plan: ?configured_files.PromptPlan = null,
        skill_plan: ?configured_files.SkillPlan = null,
        skill_plan_prepared: bool = false,

        fn capture(self: *ConventionalPromptScope) !void {
            if (self.attempted) return;
            if (self.base) |base| self.settings = try configured_files.ScopeSettings.open(self.a, self.io, base);
            self.attempted = true;
        }

        fn deinit(self: ConventionalPromptScope) void {
            if (self.settings) |scope| scope.deinit(self.a);
        }

        fn skillPlan(self: *ConventionalPromptScope) !?*const configured_files.SkillPlan {
            try self.capture();
            if (!self.skill_plan_prepared) {
                if (self.settings) |*scope| self.skill_plan = try scope.skillPlan();
                self.skill_plan_prepared = true;
            }
            if (self.skill_plan) |*plan| return plan;
            return null;
        }

        fn prepare(context_arg: *anyopaque) anyerror!void {
            const self: *ConventionalPromptScope = @ptrCast(@alignCast(context_arg));
            try self.capture();
            if (self.settings) |*scope| self.plan = try scope.promptPlan();
        }

        fn allows(context_arg: *const anyopaque, leaf: []const u8) bool {
            const self: *const ConventionalPromptScope = @ptrCast(@alignCast(context_arg));
            const plan = if (self.plan) |*rules| rules else return true;
            return plan.allowsAutomatic(leaf);
        }

        fn gate(self: *ConventionalPromptScope) configured_files.MemberGate.ConventionalPrompts {
            return .{ .context = self, .prepareFn = prepare, .allowsFn = allows };
        }
    };

    const ConventionalSkillScope = struct {
        a: Allocator,
        root: []const u8,
        owner: ?*ConventionalPromptScope = null,
        plan: ?*const configured_files.SkillPlan = null,
        logical: std.ArrayList(u8) = .empty,

        fn prepare(context_arg: *anyopaque) anyerror!void {
            const self: *ConventionalSkillScope = @ptrCast(@alignCast(context_arg));
            if (self.owner) |owner| self.plan = try owner.skillPlan();
        }

        fn allows(context_arg: *anyopaque, path: []const u8) anyerror!bool {
            const self: *ConventionalSkillScope = @ptrCast(@alignCast(context_arg));
            const plan = self.plan orelse return true;
            return plan.allowsAutomatic(self.a, &self.logical, self.root, path);
        }

        fn admitsPriorMember(_: *const anyopaque, _: []const u8) bool {
            return true;
        }

        fn gate(self: *ConventionalSkillScope) configured_files.MemberGate {
            return .{
                .context = self,
                .allowsFn = admitsPriorMember,
                .conventional_skills = .{ .context = self, .prepareFn = prepare, .allowsFn = allows },
            };
        }
    };

    fn scanConventionalSkills(self: *Inventory, source: ResourceSource, initial: ConventionalSkillScope) !void {
        var policy = initial;
        defer policy.logical.deinit(self.a);
        var entries: std.ArrayList(skills.Skill) = .empty;
        try skills.scanFilteredDir(self.a, self.io, policy.root, &entries, policy.gate());
        for (entries.items) |item| try self.add(item, source);
    }

    fn scanBase(self: *Inventory, base: []const u8, source: ResourceSource, scope: *ConventionalPromptScope) !void {
        if (!self.opts.no_skills) {
            const dir = try std.fs.path.join(self.a, &.{ base, "skills" });
            try self.scanConventionalSkills(source, .{ .a = self.a, .root = dir, .owner = scope });
        }
        if (!self.opts.no_prompt_templates) {
            const dir = try std.fs.path.join(self.a, &.{ base, "prompts" });
            _ = try self.scanWithConventionalPlan(dir, source, false, scope.gate());
        }
    }
    fn addHeldPackageMember(self: *Inventory, root: Io.Dir, resource: packages.Resource, literal: []const u8, pkg: packages.Package, comptime skill: bool) !void {
        const parent = try packages.openProjectMarkdownParent(self.io, root, literal);
        defer if (parent) |directory| directory.close(self.io);
        const directory = parent orelse root;
        const leaf = std.fs.path.basename(resource.path);
        const kind = (try directory.statFile(self.io, leaf, .{ .follow_symlinks = false })).kind;
        if (kind == .directory) return; // A .md directory is not a literal member.
        if (kind != .file) return error.UnsafeResourcePath;
        const item = if (skill)
            try skills.loadOrdinaryChild(self.a, self.io, directory, resource.path)
        else
            try prompts.loadOrdinaryChild(self.a, self.io, directory, resource.path);
        try self.add(item, .{ .project_package = .{ .name = pkg.name, .held_base = pkg.path } });
    }

    const PackageScope = enum { project, profile };

    fn loadPackages(self: *Inventory, registered: []const packages.Package, scope: PackageScope, personal: ?package_selection.RegisteredPlan, policies: package_selection.ProjectPackagePolicies) !void {
        for (registered) |pkg| {
            const source: ResourceSource = switch (scope) {
                .project => .{ .project_package = .{ .name = pkg.name } },
                .profile => .{ .profile_package = pkg.name },
            };
            const project = if (scope == .project) package_selection.projectMemberFilters(policies.installed, pkg.path) else null;
            var filters: packages.MemberFilters = project orelse if (personal) |plan| .{
                .skills = plan.personalSkillMembers(pkg.path),
                .prompts = plan.personalPromptMembers(pkg.path),
                .denied = policies.personalDenials(pkg.path),
            } else .{};
            // Presence only: palette-only policy must not select held Markdown.
            filters.palette_filter_present = switch (scope) {
                .project => policies.hasPaletteMembers(pkg.path),
                .profile => if (personal) |plan| plan.personalPaletteMembers(pkg.path) != null else false,
            };
            const load_skills = !self.opts.no_skills and pkg.loads(.skills) and
                (if (filters.skills) |members| members.len != 0 else true);
            const load_prompts = !self.opts.no_prompt_templates and pkg.loads(.prompts) and
                (if (filters.prompts) |members| members.len != 0 else true);
            // Registry selection already fixed the whole-row winner. If
            // no enabled category can contribute, don't open that winner
            // or revive a shadowed personal registration.
            const viable_skills = load_skills and pkg.mayContribute(.skills, filters.skills);
            const viable_prompts = load_prompts and pkg.mayContribute(.prompts, filters.prompts);
            if (!viable_skills and !viable_prompts) continue;
            // Keep the original manifest validation flags when anything can
            // contribute, including typed name binding before member I/O.
            const held_root: ?Io.Dir = if (project != null) try packages.openProjectMarkdownRoot(self.io, pkg) else null;
            defer if (held_root) |root| root.close(self.io);
            const info = if (held_root) |root|
                try packages.manifestForHeldProjectMembers(self.a, self.io, root, pkg, load_skills, load_prompts, filters)
            else
                try packages.manifestForMembers(self.a, self.io, pkg, load_skills, load_prompts, filters);
            if (!eq(pkg.name, info.name)) return error.PackageNameChanged;
            self.package_filter = pkg;
            defer self.package_filter = null;
            if (load_skills) for (info.skills) |skill| {
                if (skill.held_member) |literal| {
                    const root = held_root orelse return error.PackageMarkdownIdentityChanged;
                    try self.addHeldPackageMember(root, skill, literal, pkg, true);
                } else if (skill.file) {
                    if (pkg.includesFile(.skills, skill.path)) try self.add(try skills.loadFile(self.a, self.io, skill.path), source);
                } else try self.scan(skill.path, source, true);
            };
            if (load_prompts) for (info.prompts) |template| {
                if (template.held_member) |literal| {
                    const root = held_root orelse return error.PackageMarkdownIdentityChanged;
                    try self.addHeldPackageMember(root, template, literal, pkg, false);
                } else if (template.file) {
                    if (pkg.includesFile(.prompts, template.path)) try self.add(try prompts.loadFile(self.a, self.io, template.path), source);
                } else try self.scan(template.path, source, false);
            };
            if (held_root) |root| try packages.verifyProjectMarkdownRoot(self.io, root, pkg);
        }
    }

    fn scanExplicitOpened(self: *Inventory, directory: Io.Dir, display: []const u8, comptime skill: bool) !void {
        // A valid duplicate still makes an explicit directory nonempty.
        if (skill) {
            var entries: std.ArrayList(skills.Skill) = .empty;
            try skills.scanOpenedDir(self.a, self.io, directory, display, &entries);
            if (entries.items.len == 0) return error.NoResourcesAtPath;
            for (entries.items) |item| try self.add(item, .temporary);
        } else {
            var entries: std.ArrayList(prompts.PromptTemplate) = .empty;
            try prompts.scanOpenedDir(self.a, self.io, directory, display, &entries);
            for (entries.items) |item| {
                if (validPromptCommandName(item.name)) break;
            } else return error.NoResourcesAtPath;
            try self.addTemplates(entries.items, .temporary);
        }
    }

    const ExplicitAdmission = enum { outside, file, directory };

    fn explicitOwned(self: *Inventory, cwd: []const u8, arg: []const u8, marked: bool, comptime skill: bool) !ExplicitAdmission {
        // Existing native logical shorthands remain names when there is no
        // admitted directory. Never probe a nonportable bare spelling.
        if (!marked and !configured_files.isPortableRelativePath(arg)) return .outside;
        const owned = ownedExplicitParts(cwd, arg) orelse return .outside;
        var directory = try Io.Dir.cwd().openDir(self.io, cwd, .{ .follow_symlinks = false, .iterate = owned.len == 0 });
        defer directory.close(self.io);
        var display = cwd;
        for (owned.parts[0..owned.len], 0..) |part, i| {
            const final = i + 1 == owned.len;
            const info = directory.statFile(self.io, part, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => if (!marked) return .outside else if (std.mem.endsWith(u8, arg, ".md")) return err else return error.NoResourcesAtPath,
                else => return err,
            };
            if (!marked and info.kind != .directory) return .outside;
            const entry_path = try std.fs.path.join(self.a, &.{ display, part });
            switch (info.kind) {
                .directory => {
                    const opened = try directory.openDir(self.io, part, .{ .follow_symlinks = false, .iterate = final });
                    const after = opened.stat(self.io) catch |err| {
                        opened.close(self.io);
                        return err;
                    };
                    if (after.kind != .directory or after.inode != info.inode) {
                        opened.close(self.io);
                        return error.ExplicitResourceChanged;
                    }
                    directory.close(self.io);
                    directory = opened;
                    display = entry_path;
                },
                .file => {
                    if (!final) return error.NotDir;
                    if (!std.mem.endsWith(u8, part, ".md")) return error.ExpectedMarkdown;
                    const item = if (skill)
                        try skills.loadOrdinaryChild(self.a, self.io, directory, entry_path)
                    else
                        try configured_files.PromptLeaf.fromExplicitChild(prompts.PromptTemplate, self.a, self.io, directory, entry_path);
                    if (!skill and eq(part, ".md")) return error.NoResourcesAtPath;
                    try self.add(item, .temporary);
                    return .file;
                },
                else => return error.ExpectedOrdinaryResourceLeaf,
            }
        }
        try self.scanExplicitOpened(directory, display, skill);
        return .directory;
    }

    fn loadAmbient(self: *Inventory, cwd: []const u8, agent_dir: ?[]const u8) !void {
        const a = self.a;
        const io = self.io;
        const opts = self.opts;
        const project_dir: ?[]const u8 = if (opts.trusted) try std.fs.path.join(a, &.{ cwd, ".pi" }) else null;
        const registered = try package_selection.loadRegisteredRows(a, io, agent_dir, project_dir);

        // Keep even an absent capture used for personal registry selection.
        // Otherwise the first conventional prompt or declared reader takes it.
        var profile_scope: ConventionalPromptScope = .{ .a = a, .io = io, .base = agent_dir };
        defer profile_scope.deinit();
        if (registered.user.len != 0) try profile_scope.capture();
        const planned: package_selection.RegisteredPlan = plan: {
            const policy: package_selection.Policy = if (profile_scope.settings) |*scope|
                try package_selection.profilePolicyFromSettings(a, scope)
            else
                .unchanged;
            defer policy.deinit(a);
            break :plan try registered.select(a, policy);
        };

        var policies: package_selection.ProjectPackagePolicies = .{};
        if (project_dir) |project| {
            var agents_rule_bytes: configured_files.SkillPlan.RuleStorage = undefined;
            var agents_plan: ?configured_files.SkillPlan = null;
            {
                var project_scope: ConventionalPromptScope = .{ .a = a, .io = io, .base = project };
                defer project_scope.deinit();
                try self.scanBase(project, .conventional_project, &project_scope);
                // A missing or empty conventional directory does not skip
                // settings needed by declared resources or registered policy.
                try project_scope.capture();
                if (project_scope.settings) |*scope| {
                    if (!opts.no_skills) for (try skills.loadConfiguredFromSettings(a, scope)) |item| try self.add(item, .configured_project);
                    if (!opts.no_prompt_templates) for (try prompts.loadConfiguredFromSettings(a, scope)) |item| try self.add(item, .configured_project);
                    if (opts.project_package_member_filters) {
                        policies = try package_selection.projectPoliciesFromHeldSettings(
                            a,
                            scope,
                            cwd,
                            planned,
                            opts.project_package_palette_filters,
                        );
                    }
                    if (!opts.no_skills) {
                        if (try project_scope.skillPlan()) |plan| agents_plan = plan.retainRules(&agents_rule_bytes);
                    }
                }
            }
            try self.loadPackages(planned.project, .project, null, policies);
            if (!opts.no_skills) {
                const dir = try std.fs.path.join(a, &.{ cwd, ".agents", "skills" });
                if (agents_plan) |*plan| {
                    try self.scanConventionalSkills(.conventional_project, .{ .a = a, .root = dir, .plan = plan });
                } else {
                    try self.scan(dir, .conventional_project, true);
                }
            }
        }
        if (agent_dir) |dir| {
            try self.scanBase(dir, .conventional_profile, &profile_scope);
            try profile_scope.capture();
            if (profile_scope.settings) |*scope| {
                if (self.capture_owner_modes) {
                    const value = scope.parsed.value;
                    if (value != .object) return error.InvalidSettings;
                    self.owner_modes = try queue_profile.Modes.parse(value.object);
                }
                if (!opts.no_skills) for (try skills.loadConfiguredFromSettings(a, scope)) |item| try self.add(item, .configured_profile);
                if (!opts.no_prompt_templates) for (try prompts.loadConfiguredFromSettings(a, scope)) |item| try self.add(item, .configured_profile);
            }
            try self.loadPackages(planned.user, .profile, planned, policies);
        }
    }

    fn explicit(self: *Inventory, cwd: []const u8, comptime skill: bool) !void {
        const args = if (skill) self.opts.skill_args else self.opts.template_args;
        var admitted: std.StringHashMapUnmanaged(void) = .empty;
        defer admitted.deinit(self.a);
        var admitted_regular: std.StringHashMapUnmanaged(void) = .empty;
        defer admitted_regular.deinit(self.a);
        for (args) |arg| {
            const marked = pathArg(arg);
            // Remember only marked prompts already admitted into this
            // snapshot; the narrow comparison never changes the loaded path.
            const track = !skill and marked and args.len > 1;
            const key = if (track) markedPromptComparisonKey(arg) else arg;
            if (track and admitted.contains(key)) continue;
            const regular_key = if (track) markedPromptRegularFileKey(arg) else null;
            if (regular_key) |leaf| {
                if (admitted_regular.contains(leaf)) continue;
            }

            const owned = try self.explicitOwned(cwd, arg, marked, skill);
            if (owned != .outside) {
                if (track) try admitted.put(self.a, key, {});
                // Only successful ordinary FILE classification shares the
                // bare-spelling key. A directory ending .md stays distinct.
                if (owned == .file) {
                    if (regular_key) |leaf| try admitted_regular.put(self.a, leaf, {});
                }
                if (!skill and !marked) try self.bare_template_paths.append(self.a, arg);
                continue;
            }
            if (!marked) {
                if (skill) try self.named_skills.append(self.a, arg);
                continue;
            }
            // Preserve the existing explicit-only route for spellings outside
            // the new CWD cohort. Do not stat or reclassify those spellings.
            const path = try std.fs.path.resolve(self.a, &.{ cwd, arg });
            if (std.mem.endsWith(u8, path, ".md")) {
                const item = if (skill)
                    try skills.loadFile(self.a, self.io, path)
                else
                    try configured_files.PromptLeaf.fromExplicitPath(prompts.PromptTemplate, self.a, self.io, path);
                if (!skill and (eq(std.fs.path.basename(path), ".md") or !validPromptCommandName(item.name))) return error.NoResourcesAtPath;
                try self.add(item, .temporary);
            } else {
                if (!try self.scanExplicitPresence(path, .temporary, skill)) return error.NoResourcesAtPath;
            }
            if (track) try admitted.put(self.a, key, {});
        }
    }
};

pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    // These inputs are owned by the CLI for the entire session.
    opts: Options,
    cwd: []const u8,
    agent_dir: ?[]const u8,
    commands: []const Command,
    templates: []const prompts.PromptTemplate,
    found: []const skills.Skill,
    context_count: usize,
    context_prompt: []const u8,
    base: []const u8,
    bare_template_paths: []const []const u8 = &.{},

    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn load(gpa: Allocator, io: Io, cwd: []const u8, agent_dir: ?[]const u8, opts: Options) !Snapshot {
        return loadStaged(gpa, io, cwd, agent_dir, opts, null);
    }

    /// Only harvest scalars from the exact owner ScopeSettings already used
    /// for this snapshot. No separate open, project fallback or default reset.
    pub fn loadCapturingOwnerQueueModes(gpa: Allocator, io: Io, cwd: []const u8, agent_dir: ?[]const u8, opts: Options, owner_modes: *?queue_profile.Modes) !Snapshot {
        return loadStaged(gpa, io, cwd, agent_dir, opts, owner_modes);
    }

    fn loadStaged(gpa: Allocator, io: Io, cwd: []const u8, agent_dir: ?[]const u8, opts: Options, owner_modes: ?*?queue_profile.Modes) !Snapshot {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        // The returned snapshot owns the assembled text, not the raw inputs.
        var instruction_inputs = std.heap.ArenaAllocator.init(gpa);
        defer instruction_inputs.deinit();
        const input_a = instruction_inputs.allocator();
        const bundle = try context.discoverSnapshotInputs(
            input_a,
            io,
            cwd,
            agent_dir,
            opts.trusted,
            !opts.no_context_files,
            opts.system_prompt == null,
            !opts.no_default_append_system_prompt,
        );
        var inv = Inventory{ .a = a, .io = io, .opts = opts, .capture_owner_modes = owner_modes != null };
        // Explicit paths work even with automatic discovery disabled.
        try inv.explicit(cwd, true);
        try inv.explicit(cwd, false);
        if (!opts.no_skills or !opts.no_prompt_templates) try inv.loadAmbient(cwd, agent_dir);
        const selected = try inv.selection.project(a);
        for (inv.named_skills.items) |arg| {
            for (selected.found) |skill| {
                if (eq(arg, skill.name)) break;
            } else return error.UnknownSkill;
        }
        const ctx = try context.assembleContextPrompt(a, bundle.files);
        // Use the default for an empty conventional body after selection.
        // An explicitly supplied empty body still replaces the default.
        const override: ?[]const u8 = if (opts.system_prompt) |text|
            try context.promptInput(input_a, io, cwd, text)
        else if (bundle.system_override) |conventional|
            if (conventional.len == 0) null else conventional
        else
            null;
        if (opts.append_system.len > 128) return error.TooManyPromptInputs;
        // Bound only selected, configured SYSTEM and APPEND input bytes.
        var remaining: usize = 4 * 1024 * 1024;
        const selected_bytes = if (override) |text| text.len else 0;
        if (selected_bytes > remaining) return error.SystemPromptTooLarge;
        remaining -= selected_bytes;
        if (bundle.append_system.len > remaining) return error.SystemPromptTooLarge;
        remaining -= bundle.append_system.len;

        const extra = try input_a.alloc([]const u8, opts.append_system.len);
        var extra_count: usize = 0;
        var has_empty_file = false;
        for (opts.append_system) |text| {
            const held = try context.promptInput(input_a, io, cwd, text);
            if (held.len > remaining) return error.SystemPromptTooLarge;
            remaining -= held.len;
            if (held.len == 0) {
                if (text.len == 0) continue;
                // A successful nonempty input with an empty body is an @file.
                has_empty_file = true;
            }
            extra[extra_count] = held;
            extra_count += 1;
        }
        // The assembler skips empty entries. Join only when a file has a
        // position to preserve alongside other retained explicit inputs.
        if (has_empty_file and extra_count > 1) {
            extra[0] = try std.mem.join(input_a, "\n\n", extra[0..extra_count]);
            extra_count = 1;
        }
        const base = try system.assemble(a, .{
            .system_override = override,
            .append_system = bundle.append_system,
            .extra_appends = extra[0..extra_count],
            .skills_summary = if (opts.skill_reader) |reader| try skills.summarizeFor(a, selected.found, reader) else "",
        });
        if (owner_modes) |out| out.* = inv.owner_modes;
        return .{
            .arena = arena,
            .opts = opts,
            .cwd = cwd,
            .agent_dir = agent_dir,
            .commands = selected.commands,
            .templates = selected.templates,
            .found = selected.found,
            .context_count = bundle.files.len,
            .context_prompt = ctx,
            .base = base,
            .bare_template_paths = inv.bare_template_paths.items,
        };
    }

    pub fn systemPrompt(self: *const Snapshot, gpa: Allocator, thinking: ?[]const u8) ![]u8 {
        const level = try thinkingLevel(thinking orelse "off");
        return system.assemble(gpa, .{ .base_prompt = self.base, .thinking_level = if (eq(level, "off")) null else level });
    }

    pub fn initialTemplate(self: *const Snapshot, gpa: Allocator, arg: []const u8, model: []const u8, provider: []const u8) !?[]u8 {
        if (pathArg(arg)) return null;
        for (self.bare_template_paths) |declared| if (eq(arg, declared)) return null;
        const template = prompts.findByName(self.templates, arg) orelse return error.UnknownTemplate;
        return try prompts.invoke(gpa, template, "", self.cwd, model, provider);
    }

    /// Only expand at command position; expanded text is never reinterpreted.
    pub fn expand(self: *const Snapshot, gpa: Allocator, input: []const u8, model: []const u8, provider: []const u8) !?[]u8 {
        if (input.len == 0 or input[0] != '/') return null;
        // Preserve the native skill delimiter policy. The ECMAScript
        // whitespace grammar is specific to prompt templates.
        if (std.mem.startsWith(u8, input, "/skill:")) {
            const end = std.mem.indexOfAny(u8, input, " \t\r\n") orelse input.len;
            const name = input[1..end];
            const args = std.mem.trimStart(u8, input[end..], " \t\r\n");
            for (self.found) |skill| {
                if (!eq(name["skill:".len..], skill.name)) continue;
                return try skills.invocation(gpa, skill, self.cwd, args);
            }
            return error.UnknownSkill;
        }
        const end = prompts.nameLength(input);
        const template = prompts.findByName(self.templates, input[1..end]) orelse return null;
        return try prompts.invoke(gpa, template, input[end..], self.cwd, model, provider);
    }
};

test "strict CR-only prompt frontmatter keeps raw resources and supplies only the selected body" {
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = path_buf[0..try tmp.dir.realPath(io, &path_buf)];

    const Example = struct {
        file: []const u8,
        command: []const u8,
        raw: []const u8,
        expected: []const u8,
    };
    const examples = [_]Example{
        .{
            .file = "classic.md",
            .command = "/classic kept",
            .raw = "\xef\xbb\xbf---\rdescription: Fictional CR prompt\rargument-hint: '<value>'\r---\r  first $1\rsecond line \r\t",
            .expected = "first kept\nsecond line",
        },
        .{
            .file = "lf.md",
            .command = "/lf kept",
            .raw = "---\ndescription: LF control\n---\n first $1\nlast \n",
            .expected = " first kept\nlast \n",
        },
        .{
            .file = "crlf.md",
            .command = "/crlf kept",
            .raw = "---\r\ndescription: CRLF control\r\n---\r\n first $1\r\nlast \r\n",
            .expected = " first kept\r\nlast \r\n",
        },
        .{
            .file = "mixed.md",
            .command = "/mixed kept",
            .raw = "---\rdescription: Mixed control\r---\n first $1\r\n",
            .expected = "---\rdescription: Mixed control\r---\n first kept\r\n",
        },
        .{
            .file = "unclosed.md",
            .command = "/unclosed kept",
            .raw = "---\rdescription: Unclosed control\r first $1\r",
            .expected = "---\rdescription: Unclosed control\r first kept\r",
        },
        .{
            .file = "ambiguous.md",
            .command = "/ambiguous kept",
            .raw = "---\rdescription: Ambiguous control\r---suffix\r---\r first $1",
            .expected = "---\rdescription: Ambiguous control\r---suffix\r---\r first kept",
        },
    };
    var paths: [examples.len][]const u8 = undefined;
    for (examples, &paths) |example, *path| {
        try tmp.dir.writeFile(io, .{ .sub_path = example.file, .data = example.raw });
        path.* = example.file;
    }

    var snapshot = try Snapshot.load(a, io, cwd, null, .{
        .no_context_files = true,
        .no_skills = true,
        .no_prompt_templates = true,
        .template_args = &paths,
        .system_prompt = "Fictional system input.",
        .no_default_append_system_prompt = true,
    });
    defer snapshot.deinit();
    try t.expectEqual(@as(usize, examples.len), snapshot.templates.len);
    try t.expectEqual(@as(usize, examples.len), snapshot.commands.len);
    try t.expectEqualStrings("classic", snapshot.commands[0].name);
    try t.expectEqualStrings("Fictional CR prompt", snapshot.commands[0].description);
    try t.expectEqualStrings("<value>", snapshot.commands[0].argumentHint.?);
    try t.expectEqualStrings("temporary", snapshot.commands[0].sourceInfo.scope);
    for (examples, snapshot.templates) |example, template| {
        try t.expectEqualStrings(example.raw, template.content);
        const expanded = (try snapshot.expand(a, example.command, "", "")) orelse return error.TestUnexpectedResult;
        defer a.free(expanded);
        try t.expectEqualStrings(example.expected, expanded);
    }
}

test "a smaller instruction snapshot fits beside the last good file-backed prompt" {
    const t = std.testing;
    const plain = t.io;
    const Budget = struct {
        live: usize = 0,
        peak: usize = 0,
        ceiling: usize = std.math.maxInt(usize),

        fn allocator(self: *@This()) Allocator {
            return .{
                .ptr = self,
                .vtable = &.{
                    .alloc = alloc,
                    .resize = Allocator.noResize,
                    .remap = Allocator.noRemap,
                    .free = free,
                },
            };
        }

        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (len > self.ceiling -| self.live) return null;
            const bytes = t.allocator.rawAlloc(len, alignment, ret_addr) orelse return null;
            self.live += len;
            self.peak = @max(self.peak, self.live);
            return bytes;
        }

        fn free(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.live -= bytes.len;
            t.allocator.rawFree(bytes, alignment, ret_addr);
        }
    };

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = path[0..try tmp.dir.realPath(plain, &path)];
    const old_len = 256 * 1024;
    const old_text = try t.allocator.alloc(u8, old_len);
    defer t.allocator.free(old_text);
    @memset(old_text, 'L');
    const addendum = "Fictional retained append";
    const suffix = "\n\n" ++ addendum;
    const next_text = "Fictional next system prompt";
    const next_prompt = next_text ++ suffix;
    const file_opts: Options = .{
        .no_context_files = true,
        .no_skills = true,
        .no_prompt_templates = true,
        .system_prompt = "@selected.md",
        .append_system = &.{"@append.md"},
        .no_default_append_system_prompt = true,
    };
    try tmp.dir.writeFile(plain, .{ .sub_path = "selected.md", .data = old_text });
    try tmp.dir.writeFile(plain, .{ .sub_path = "append.md", .data = addendum });

    var literal_budget: Budget = .{};
    const assembled_only = measure: {
        var literal_opts = file_opts;
        literal_opts.system_prompt = old_text;
        literal_opts.append_system = &.{addendum};
        var literal = try Snapshot.load(literal_budget.allocator(), plain, root, null, literal_opts);
        defer literal.deinit();
        try t.expectEqual(@as(usize, old_len + suffix.len), literal.base.len);
        try t.expect(eq(old_text, literal.base[0..old_len]));
        try t.expectEqualStrings(suffix, literal.base[old_len..]);
        break :measure literal_budget.live;
    };
    try t.expectEqual(@as(usize, 0), literal_budget.live);

    var shared: Budget = .{};
    var last_good = try Snapshot.load(shared.allocator(), plain, root, null, file_opts);
    defer last_good.deinit();
    const held = shared.live;
    const old_prompt = last_good.base.ptr;

    try tmp.dir.writeFile(plain, .{ .sub_path = "selected.md", .data = next_text });
    var small_budget: Budget = .{};
    {
        var small = try Snapshot.load(small_budget.allocator(), plain, root, null, file_opts);
        defer small.deinit();
        try t.expectEqualStrings(next_prompt, small.base);
    }
    try t.expectEqual(@as(usize, 0), small_budget.live);

    // The previous assembled prompt and the complete smaller stage fit.
    // The old arena also kept the large raw file beside the 1.5x output
    // reservation, which already exceeds this ceiling before staging starts.
    shared.ceiling = assembled_only + small_budget.peak + 1024;
    try t.expect(shared.ceiling < old_len * 5 / 2);
    {
        var fresh = try Snapshot.load(shared.allocator(), plain, root, null, file_opts);
        defer fresh.deinit();
        try t.expectEqualStrings(next_prompt, fresh.base);
    }
    try t.expectEqual(assembled_only, held);
    try t.expectEqual(held, shared.live);

    // Assemble a changed context before a malformed explicit append fails.
    // The discarded stage must release both arenas without touching last_good.
    try tmp.dir.createDirPath(plain, "profile");
    try tmp.dir.writeFile(plain, .{ .sub_path = "profile/AGENTS.md", .data = "Fictional uncommitted instructions" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "append.md", .data = "invalid\x00append" });
    const profile = try std.fs.path.join(t.allocator, &.{ root, "profile" });
    defer t.allocator.free(profile);
    var bad_opts = file_opts;
    bad_opts.no_context_files = false;
    shared.ceiling = std.math.maxInt(usize);
    try t.expectError(error.InvalidContextEncoding, Snapshot.load(shared.allocator(), plain, root, profile, bad_opts));
    try t.expectEqual(held, shared.live);
    try t.expect(old_prompt == last_good.base.ptr);
    try t.expectEqual(@as(usize, old_len + suffix.len), last_good.base.len);
    try t.expect(eq(old_text, last_good.base[0..old_len]));
    try t.expectEqualStrings(suffix, last_good.base[old_len..]);
    try t.expectEqualStrings("", last_good.context_prompt);
}

test "plain command descriptions keep whole graphemes at the byte cap" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pad = try a.alloc(u8, command_description_limit);
    @memset(pad, 'x');

    const accent_start = pad[0 .. pad.len - 1];
    const accent = try std.mem.concat(a, u8, &.{ accent_start, "e\u{0301} and more" });
    const prior = try markdown.parse(accent).describe(a, command_description_limit);
    try t.expectEqualStrings(accent[0..command_description_limit], prior);
    const candidate: Candidate = .{
        .source = .temporary,
        .payload = .{ .prompt = .{ .name = "fixture", .path = "fixture.md", .content = accent } },
    };
    const command = try candidate.command(a);
    try t.expectEqualStrings(accent_start, command.description);
    try t.expectEqualStrings("fixture", command.name);
    try t.expectEqualStrings("fixture.md", command.sourceInfo.path);

    const joined_prefix = "\u{1f469}\u{200d}";
    const joined_start = pad[0 .. pad.len - joined_prefix.len];
    const joined = try std.mem.concat(a, u8, &.{ joined_start, joined_prefix, "\u{1f4bb} and more" });
    const joined_header = try std.mem.concat(a, u8, &.{ "---\ndescription: ", joined, "\n---\nHeld body" });
    const joined_doc = markdown.parse(joined_header);
    try t.expect(joined_doc.has_description);
    try t.expectEqualStrings("Held body", joined_doc.body);
    try t.expectEqualStrings(joined[0..command_description_limit], try joined_doc.describe(a, command_description_limit));
    try t.expectEqualStrings(joined_start, try describeCommand(a, joined_doc));

    const fitting = try std.mem.concat(a, u8, &.{ pad[0 .. pad.len - "e\u{0301}".len], "e\u{0301}" });
    const scalar_cut = try std.mem.concat(a, u8, &.{ accent_start, "\u{00e9} and more" });
    const ascii = try std.mem.concat(a, u8, &.{ pad, "y" });
    const crlf = try std.mem.concat(a, u8, &.{ accent_start, "\r\n" });
    const invalid = try std.mem.concat(a, u8, &.{ pad, "\xccx" });
    for ([_][]const u8{ fitting, scalar_cut, ascii, crlf, invalid }) |raw| {
        const doc: markdown.Document = .{ .body = "", .description = raw };
        try t.expectEqualStrings(try doc.describe(a, command_description_limit), try describeCommand(a, doc));
    }

    const literal: markdown.Document = .{ .body = "", .description = accent, .style = .literal };
    try t.expectEqualStrings(try literal.describe(a, command_description_limit), try describeCommand(a, literal));
}

test "selected prompt descriptions fall back for plain typed values without changing the winner" {
    const t = std.testing;
    const body = " \t#\r\n## Owned body title ###\r\nKeep $1.\r\n";
    const blank_body = " \t#\r\n \r\n";
    for ([_]struct { field: []const u8, summary: []const u8, blank: bool = false }{
        .{ .field = "true # typed", .summary = "Owned body title" },
        .{ .field = "42", .summary = "Owned body title" },
        .{ .field = "null", .summary = "Owned body title" },
        .{ .field = "'true' # string", .summary = "true" },
        .{ .field = "\"42\"", .summary = "42" },
        .{ .field = ">-\r\n  true", .summary = "true" },
        .{ .field = "|\r\n  null\r\n  42", .summary = "null\n42" },
        .{ .field = "true", .summary = "", .blank = true },
    }) |example| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const chosen_body = if (example.blank) blank_body else body;
        const content = try std.mem.concat(a, u8, &.{
            "---\r\ndescription: ", example.field, "\r\nargument-hint: 'true'\r\n---\r\n", chosen_body,
        });
        var plan: SelectionPlan = .{};
        try plan.accept(a, .{
            .source = .conventional_profile,
            .payload = .{ .prompt = .{
                .name = "chosen",
                .path = "fictional/conventional/chosen.md",
                .content = "---\ndescription: Lower-ranked description\n---\nWrong body.",
            } },
        }, true);
        try plan.accept(a, .{
            .source = .configured_profile,
            .payload = .{ .prompt = .{
                .name = "chosen",
                .path = "fictional/configured/chosen.md",
                .content = content,
            } },
        }, true);
        try plan.accept(a, .{
            .source = .temporary,
            .payload = .{ .skill = .{
                .name = "control",
                .path = "fictional/control.md",
                .content = "---\ndescription: true\n---\nSkill body.",
            } },
        }, true);

        const selected = try plan.project(a);
        try t.expectEqual(@as(usize, 2), selected.commands.len);
        try t.expectEqual(@as(usize, 1), selected.templates.len);
        try t.expectEqual(@as(usize, 1), selected.found.len);
        try t.expectEqualStrings("chosen", selected.commands[0].name);
        try t.expectEqualStrings("fictional/configured/chosen.md", selected.commands[0].sourceInfo.path);
        try t.expectEqualStrings(example.summary, selected.commands[0].description);
        try t.expectEqualStrings("true", selected.commands[0].argumentHint.?);
        try t.expectEqualStrings("skill:control", selected.commands[1].name);
        try t.expectEqualStrings("true", selected.commands[1].description);
        try t.expectEqualStrings(content, selected.templates[0].content);
        try t.expectEqualStrings(chosen_body, markdown.parse(selected.templates[0].content).body);
        const expanded = try prompts.invoke(a, selected.templates[0], "fictional", "", "", "");
        try t.expectEqualStrings(if (example.blank) blank_body else " \t#\r\n## Owned body title ###\r\nKeep fictional.\r\n", expanded);
    }
}

test "selected prompt hints omit plain typed scalars without changing skill or expansion" {
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "work");
    try tmp.dir.createDirPath(io, "profile");
    try tmp.dir.writeFile(io, .{ .sub_path = "profile/settings.json", .data = "{\"prompts\":[\"selected.md\"]}" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "work/control.md",
        .data = "---\nname: control-skill\ndescription: Fixture skill\nargument-hint: true\n---\nSkill body.",
    });
    const cwd = try tmp.dir.realPathFileAlloc(io, "work", a);
    defer a.free(cwd);
    const profile = try tmp.dir.realPathFileAlloc(io, "profile", a);
    defer a.free(profile);
    const path = try std.fs.path.join(a, &.{ profile, "selected.md" });
    defer a.free(path);
    const opts: Options = .{
        .no_context_files = true,
        .no_skills = true,
        .no_default_append_system_prompt = true,
        .system_prompt = "Fictional system.",
        .skill_args = &.{"./control.md"},
    };

    const body = "Keep $1.\n\n";
    var long_hint: [513]u8 = undefined;
    @memset(long_hint[0..], 'x');
    for ([_]struct { value: []const u8, hint: ?[]const u8 }{
        .{ .value = "true # plain", .hint = null },
        .{ .value = "'true' # quoted", .hint = "true" },
        .{ .value = "false", .hint = null },
        .{ .value = "-42", .hint = null },
        .{ .value = "42", .hint = null },
        .{ .value = "\"42\"", .hint = "42" },
        .{ .value = "null", .hint = null },
        .{ .value = "'null'", .hint = "null" },
        .{ .value = "42 items", .hint = "42 items" },
        .{ .value = long_hint[0..512], .hint = long_hint[0..512] },
        .{ .value = &long_hint, .hint = null },
    }) |example| {
        const source = try std.fmt.allocPrint(a, "---\ndescription: Selected prompt\nargument-hint: {s}\n---\n" ++ body, .{example.value});
        defer a.free(source);
        try tmp.dir.writeFile(io, .{ .sub_path = "profile/selected.md", .data = source });
        var snapshot = try Snapshot.load(a, io, cwd, profile, opts);
        defer snapshot.deinit();
        try t.expectEqual(@as(usize, 2), snapshot.commands.len);
        try t.expectEqual(@as(usize, 1), snapshot.templates.len);
        try t.expectEqualStrings("skill:control-skill", snapshot.commands[0].name);
        try t.expectEqualStrings("true", snapshot.commands[0].argumentHint.?);

        const command = snapshot.commands[1];
        try t.expectEqualStrings("selected", command.name);
        try t.expectEqualStrings("Selected prompt", command.description);
        try t.expectEqualStrings("prompt", command.source);
        try t.expectEqualStrings("user", command.sourceInfo.scope);
        try t.expectEqualStrings(path, command.sourceInfo.path);
        if (example.hint) |expected|
            try t.expectEqualStrings(expected, command.argumentHint.?)
        else
            try t.expect(command.argumentHint == null);

        try t.expectEqualStrings(source, snapshot.templates[0].content);
        const expanded = (try snapshot.expand(a, "/selected fictional", "model", "mock")).?;
        defer a.free(expanded);
        try t.expectEqualStrings("Keep fictional.\n\n", expanded);
    }
}

test "configured prompt order keeps the first ranked choice at the same literal path" {
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".pi/prompts");
    try tmp.dir.createDirPath(io, ".pi/other");
    try tmp.dir.writeFile(io, .{ .sub_path = ".pi/prompts/choice.md", .data = "fictional conventional choice $1" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".pi/other/choice.md", .data = "fictional other choice $1" });
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const first_path = try std.fs.path.join(a, &.{ cwd, ".pi", "prompts", "choice.md" });
    defer a.free(first_path);
    const other_path = try std.fs.path.join(a, &.{ cwd, ".pi", "other", "choice.md" });
    defer a.free(other_path);

    const orders = [_]struct { settings: []const u8, other_first: bool }{
        .{ .settings = "{\"prompts\":[\"prompts/choice.md\",\"other/choice.md\"]}", .other_first = false },
        .{ .settings = "{\"prompts\":[\"other/choice.md\",\"prompts/choice.md\"]}", .other_first = true },
    };
    for (orders) |order| {
        try tmp.dir.writeFile(io, .{ .sub_path = ".pi/settings.json", .data = order.settings });
        for ([_]bool{ false, true }) |prefer_configured| {
            var snapshot = try Snapshot.load(a, io, cwd, null, .{
                .trusted = true,
                .no_context_files = true,
                .no_skills = true,
                .prefer_configured_resources = prefer_configured,
                .system_prompt = "Fictional system input.",
                .no_default_append_system_prompt = true,
            });
            defer snapshot.deinit();
            const other = prefer_configured and order.other_first;
            const expected_path = if (other) other_path else first_path;
            try t.expectEqual(@as(usize, 1), snapshot.commands.len);
            try t.expectEqual(@as(usize, 1), snapshot.templates.len);
            try t.expectEqualStrings("choice", snapshot.commands[0].name);
            try t.expectEqualStrings(expected_path, snapshot.commands[0].sourceInfo.path);
            try t.expectEqualStrings(expected_path, snapshot.templates[0].path);
            try t.expectEqualStrings("project", snapshot.commands[0].sourceInfo.scope);
            try t.expectEqualStrings("local", snapshot.commands[0].sourceInfo.source);
            try t.expectEqualStrings("top-level", snapshot.commands[0].sourceInfo.origin);
            const expanded = (try snapshot.expand(a, "/choice kept", "", "")) orelse return error.TestUnexpectedResult;
            defer a.free(expanded);
            try t.expectEqualStrings(if (other) "fictional other choice kept" else "fictional conventional choice kept", expanded);
        }
    }
}

test "explicit kind eligibility never probes outside its literal CWD cohort" {
    const t = std.testing;
    const windows = @import("builtin").os.tag == .windows;
    const cwd = if (windows) "C:\\owned\\case" else "/owned/case";
    const direct = (ownedExplicitParts(cwd, "bare-child") orelse return error.MissingFixtureEligibility);
    try t.expectEqual(@as(usize, 1), direct.len);
    try t.expectEqualStrings("bare-child", direct.parts[0]);
    const nested = (ownedExplicitParts(cwd, "./.agents/notes.md") orelse return error.MissingFixtureEligibility);
    try t.expectEqual(@as(usize, 2), nested.len);
    try t.expectEqualStrings("notes.md", nested.parts[1]);
    const absolute = if (windows) "c:/owned/case/thin.md" else "/owned/case/thin.md";
    try t.expectEqualStrings("thin.md", (ownedExplicitParts(cwd, absolute) orelse return error.MissingFixtureEligibility).parts[0]);
    try t.expect(ownedExplicitParts(cwd, if (windows) "C:\\owned\\case-other\\thing.md" else "/owned/case-other/thing.md") == null);
    for ([_][]const u8{ "../peer.md", "dir/../peer.md", "a:extra", ".\\..\\peer.md", "bad\x00name", "" }) |arg|
        try t.expect(ownedExplicitParts(cwd, arg) == null);
}

test "profile prompt members narrow declarations before member I/O" {
    const t = std.testing;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var absolute: [Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = absolute[0..try tmp.dir.realPath(plain, &absolute)];
    const profile = try std.fs.path.join(a, &.{ cwd, "profile" });
    const root = try std.fs.path.join(a, &.{ profile, "pkg" });
    const Probe = struct {
        threadlocal var no_manifest = false;
        threadlocal var trips: usize = 0;

        fn refused(path: []const u8) bool {
            const leaf = std.fs.path.basename(path);
            const denied = eq(leaf, "denied.md") or eq(leaf, "undeclared.md") or eq(leaf, "declared-glob") or
                eq(leaf, "nested-denied.md") or (no_manifest and eq(leaf, "package.json"));
            if (denied) trips += 1;
            return denied;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (refused(path)) return error.AccessDenied;
            return std.testing.io.vtable.dirStatFile(userdata, dir, path, opts);
        }

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (refused(path)) return error.AccessDenied;
            return std.testing.io.vtable.dirOpenFile(userdata, dir, path, opts);
        }
    };

    for ([_][]const u8{ "profile/pkg/prompts/folder.md", "profile/pkg/declared-glob", "profile/pkg/skills" }) |dir|
        try tmp.dir.createDirPath(plain, dir);
    try tmp.dir.writeFile(plain, .{
        .sub_path = "profile/packages.json",
        .data = try std.json.Stringify.valueAlloc(a, [_]packages.Package{.{ .name = "fixture", .path = root }}, .{ .emit_null_optional_fields = false }),
    });
    try tmp.dir.writeFile(plain, .{
        .sub_path = "profile/pkg/package.json",
        .data = "{\"name\":\"fixture\",\"pi\":{\"skills\":[\"skills/keep-skill.md\"],\"prompts\":[\"./prompts/keep.md\",\"prompts/denied.md\",\"declared-glob/*.md\",\"prompts/folder.md\"]}}",
    });
    try tmp.dir.writeFile(plain, .{
        .sub_path = "profile/settings.json",
        .data = "{\"packages\":[{\"source\":\"./pkg\",\"prompts\":[\"prompts/keep.md\",\"prompts/undeclared.md\",\"prompts/folder.md\"]}]}",
    });
    try tmp.dir.writeFile(plain, .{ .sub_path = "profile/pkg/skills/keep-skill.md", .data = "---\ndescription: retained skill\n---\nfictional" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "profile/pkg/prompts/keep.md", .data = "admitted fictional prompt" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "profile/pkg/prompts/denied.md", .data = "\xff" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "profile/pkg/prompts/undeclared.md", .data = "\xff" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "profile/pkg/prompts/folder.md/nested-denied.md", .data = "\xff" });

    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.open;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    Probe.no_manifest = false;
    Probe.trips = 0;
    defer {
        Probe.no_manifest = false;
        Probe.trips = 0;
    }

    var selected = try Snapshot.load(t.allocator, io, cwd, profile, .{ .no_context_files = true });
    defer selected.deinit();
    try t.expectEqual(@as(usize, 0), Probe.trips);
    try t.expectEqual(@as(usize, 2), selected.commands.len);
    try t.expectEqualStrings("skill:keep-skill", selected.commands[0].name);
    try t.expectEqualStrings("keep", selected.commands[1].name);
    try t.expectEqualStrings("user", selected.commands[1].sourceInfo.scope);

    try tmp.dir.writeFile(plain, .{ .sub_path = "profile/settings.json", .data = "{\"packages\":[{\"source\":\"./pkg\",\"prompts\":[]}]}" });
    var skills_only = try Snapshot.load(t.allocator, io, cwd, profile, .{ .no_context_files = true });
    defer skills_only.deinit();
    try t.expectEqual(@as(usize, 0), Probe.trips);
    try t.expectEqual(@as(usize, 1), skills_only.commands.len);
    try t.expectEqualStrings("skill:keep-skill", skills_only.commands[0].name);

    Probe.no_manifest = true;
    var neither = try Snapshot.load(t.allocator, io, cwd, profile, .{ .no_context_files = true, .no_skills = true });
    defer neither.deinit();
    try t.expectEqual(@as(usize, 0), Probe.trips);
    try t.expectEqual(@as(usize, 0), neither.commands.len);

    try t.expectError(error.InvalidPackagePromptPath, package_selection.parse(t.allocator, "{\"packages\":[{\"source\":\"./pkg\",\"prompts\":[\"prompts/*.md\"]}]}", profile));
}

test "conventional skill rules keep denied markers terminal and share the prompt settings capture" {
    const t = std.testing;
    const plain = t.io;
    const StageProbe = struct {
        const ScopeDir = enum { profile, project, profile_skills, blocked, kept };
        threadlocal var opened: [5]?Io.Dir = [_]?Io.Dir{null} ** 5;
        threadlocal var owner_base: []const u8 = "";
        threadlocal var project_base: []const u8 = "";
        threadlocal var owner_skill_root: []const u8 = "";
        threadlocal var owner_settings: usize = 0;
        threadlocal var project_settings: usize = 0;
        threadlocal var owner_marker_stats: usize = 0;
        threadlocal var owner_marker_opens: usize = 0;
        threadlocal var blocked_stats: usize = 0;
        threadlocal var blocked_opens: usize = 0;
        threadlocal var kept_opens: usize = 0;
        threadlocal var nested_probes: usize = 0;
        threadlocal var sibling_probes: usize = 0;
        threadlocal var ignored_probes: usize = 0;
        threadlocal var body_follows_settings: bool = true;
        threadlocal var fail_project_settings: bool = false;

        fn reset(owner_dir: []const u8, project_dir: []const u8, skill_root: []const u8) void {
            opened = [_]?Io.Dir{null} ** 5;
            owner_base = owner_dir;
            project_base = project_dir;
            owner_skill_root = skill_root;
            owner_settings = 0;
            project_settings = 0;
            owner_marker_stats = 0;
            owner_marker_opens = 0;
            blocked_stats = 0;
            blocked_opens = 0;
            kept_opens = 0;
            nested_probes = 0;
            sibling_probes = 0;
            ignored_probes = 0;
            body_follows_settings = true;
            fail_project_settings = false;
        }

        fn isDir(dir: Io.Dir, which: ScopeDir) bool {
            const expected = opened[@intFromEnum(which)] orelse return false;
            return expected.handle == dir.handle;
        }

        fn remember(which: ScopeDir, dir: Io.Dir) void {
            opened[@intFromEnum(which)] = dir;
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            const leaf = std.fs.path.basename(path);
            if (eq(leaf, "owner-inside") or eq(leaf, "blocked-inside")) nested_probes += 1;
            if (eq(leaf, "ignored-ordinary")) ignored_probes += 1;
            const child = try std.testing.io.vtable.dirOpenDir(userdata, dir, path, flags);
            for (&opened) |*slot| {
                if (slot.*) |prior| {
                    if (prior.handle == child.handle) slot.* = null;
                }
            }
            if (eq(path, owner_base)) remember(.profile, child);
            if (eq(path, project_base)) remember(.project, child);
            if (eq(path, owner_skill_root)) remember(.profile_skills, child);
            if (eq(leaf, "blocked-marker")) remember(.blocked, child);
            if (eq(leaf, "kept-marker")) remember(.kept, child);
            return child;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (eq(path, "settings.json")) {
                if (isDir(dir, .profile)) owner_settings += 1;
                if (isDir(dir, .project)) {
                    project_settings += 1;
                    if (fail_project_settings) return error.AccessDenied;
                }
            }
            if (eq(path, "SKILL.md")) {
                if (isDir(dir, .profile_skills)) owner_marker_stats += 1;
                if (isDir(dir, .blocked)) blocked_stats += 1;
            }
            if (eq(path, "side-example.md")) sibling_probes += 1;
            return std.testing.io.vtable.dirStatFile(userdata, dir, path, flags);
        }

        fn openFile(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (eq(path, "SKILL.md")) {
                if (isDir(dir, .profile_skills)) {
                    owner_marker_opens += 1;
                    if (owner_settings != 1) body_follows_settings = false;
                }
                if (isDir(dir, .blocked)) {
                    blocked_opens += 1;
                    if (project_settings != 1) body_follows_settings = false;
                }
                if (isDir(dir, .kept)) {
                    kept_opens += 1;
                    if (project_settings != 1) body_follows_settings = false;
                }
            }
            if (eq(path, "side-example.md")) sibling_probes += 1;
            if (eq(path, "owner-prompt.md") and owner_settings != 1) body_follows_settings = false;
            if (eq(path, "project-prompt.md") and project_settings != 1) body_follows_settings = false;
            return std.testing.io.vtable.dirOpenFile(userdata, dir, path, flags);
        }

        fn noExamples() !void {
            try std.testing.expectEqual(@as(usize, 0), nested_probes);
            try std.testing.expectEqual(@as(usize, 0), sibling_probes);
            try std.testing.expectEqual(@as(usize, 0), ignored_probes);
        }

        fn hasBody(snap: *const Snapshot, command: []const u8, expected: []const u8) !void {
            const answer = (try snap.expand(std.testing.allocator, command, "fixture", "fixture")) orelse return error.TestUnexpectedResult;
            defer std.testing.allocator.free(answer);
            try std.testing.expect(std.mem.indexOf(u8, answer, expected) != null);
        }

        fn noSkill(snap: *const Snapshot, name: []const u8) !void {
            try std.testing.expectError(error.UnknownSkill, snap.expand(std.testing.allocator, name, "fixture", "fixture"));
            for (snap.commands) |command| try std.testing.expect(!eq(command.name, name[1..]));
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const items = [_]struct { path: []const u8, content: []const u8 }{
        .{ .path = "profile/skills/SKILL.md", .content = "---\nname: owner-marker\ndescription: Fictional root marker\n---\nFictional owner marker" },
        .{ .path = "profile/skills/side-example.md", .content = "---\nname: owner-side-example\ndescription: Fictional example\n---\nFictional sibling" },
        .{ .path = "profile/skills/owner-inside/SKILL.md", .content = "---\nname: owner-nested-example\n---\nFictional nested example" },
        .{ .path = "profile/prompts/owner-prompt.md", .content = "Fictional owner prompt" },
        .{ .path = "profile/declared/manual.md", .content = "---\nname: declared-only\n---\nFictional declared body" },
        .{ .path = "profile/package-owned/package.json", .content = "{\"name\":\"fixture-skill-package\",\"pi\":{\"skills\":[\"skills\"]}}" },
        .{ .path = "profile/package-owned/skills/review/SKILL.md", .content = "---\nname: registered-skill\n---\nFictional registered body" },
        .{ .path = "work/.pi/skills/blocked-marker/SKILL.md", .content = "---\nname: blocked-skill\n---\nFictional blocked marker" },
        .{ .path = "work/.pi/skills/blocked-marker/blocked-inside/SKILL.md", .content = "---\nname: project-nested-example\n---\nFictional nested example" },
        .{ .path = "work/.pi/skills/kept-marker/SKILL.md", .content = "---\nname: kept-skill\n---\nFictional chosen body" },
        .{ .path = "work/.pi/skills/ignored-ordinary/SKILL.md", .content = "---\nname: ignored-skill\n---\nFictional ignored body" },
        .{ .path = "work/.pi/skills/.ignore", .content = "ignored-ordinary/\n" },
        .{ .path = "work/.pi/prompts/project-prompt.md", .content = "Fictional project prompt" },
        .{ .path = "work/.agents/skills/legacy/SKILL.md", .content = "---\nname: agents-legacy\n---\nFictional agents body" },
        .{ .path = "work/manual/explicit-file.md", .content = "---\nname: manual-file\n---\nFictional explicit file" },
        .{ .path = "work/manual-dir/SKILL.md", .content = "---\nname: manual-directory\n---\nFictional explicit directory" },
    };
    for (items) |item| {
        try tmp.dir.createDirPath(plain, std.fs.path.dirname(item.path).?);
        try tmp.dir.writeFile(plain, .{ .sub_path = item.path, .data = item.content });
    }
    const owner_dir = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const project = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const project_settings_path = "work/.pi/settings.json";
    const project_base = try std.fs.path.join(a, &.{ project, ".pi" });
    const owner_skill_root = try std.fs.path.join(a, &.{ owner_dir, "skills" });
    const owned_pkg: packages.Package = .{
        .name = "fixture-skill-package",
        .path = try tmp.dir.realPathFileAlloc(plain, "profile/package-owned", a),
    };
    try tmp.dir.writeFile(plain, .{
        .sub_path = "profile/packages.json",
        .data = try std.json.Stringify.valueAlloc(a, [_]packages.Package{owned_pkg}, .{ .emit_null_optional_fields = false }),
    });
    try tmp.dir.writeFile(plain, .{ .sub_path = project_settings_path, .data = "{}" });

    var table = plain.vtable.*;
    table.dirOpenDir = StageProbe.openDir;
    table.dirStatFile = StageProbe.stat;
    table.dirOpenFile = StageProbe.openFile;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    defer StageProbe.reset("", "", "");
    const opts: Options = .{
        .trusted = true,
        .no_context_files = true,
        .no_default_append_system_prompt = true,
        .system_prompt = "Fictional instructions.",
        .skill_args = &.{ "./manual/explicit-file.md", "./manual-dir" },
    };
    StageProbe.reset(owner_dir, project_base, owner_skill_root);
    var initial = try Snapshot.load(t.allocator, io, project, owner_dir, opts);
    defer initial.deinit();
    try StageProbe.hasBody(&initial, "/skill:owner-marker", "Fictional owner marker");
    try StageProbe.hasBody(&initial, "/skill:blocked-skill", "Fictional blocked marker");
    try t.expectEqual(@as(usize, 1), StageProbe.owner_settings);
    try t.expectEqual(@as(usize, 1), StageProbe.project_settings);
    try t.expect(StageProbe.body_follows_settings);
    try StageProbe.noExamples();

    const policies = [_]struct { owner: []const u8, project: []const u8 }{
        .{
            .owner = "{\"skills\":[\"-skills/SKILL.md\",\"+skills/SKILL.md\",\"-skills/review/SKILL.md\"," ++
                "\"declared/manual.md\",\"-declared/manual.md\",\"+declared/manual.md\"]}",
            .project = "{\"skills\":[\"!skills/**/SKILL.md\",\"-skills/blocked-marker/SKILL.md\",\"+skills/blocked-marker/SKILL.md\"," ++
                "\"+skills/kept-marker/SKILL.md\",\"+skills/ignored-ordinary/SKILL.md\",\"-skills/legacy/SKILL.md\"]}",
        },
        .{
            .owner = "{\"skills\":[\"+skills/SKILL.md\",\"-skills/SKILL.md\",\"-skills/review/SKILL.md\"," ++
                "\"declared/manual.md\",\"-declared/manual.md\",\"+declared/manual.md\"]}",
            .project = "{\"skills\":[\"!skills/**/SKILL.md\",\"+skills/blocked-marker/SKILL.md\",\"-skills/blocked-marker/SKILL.md\"," ++
                "\"+skills/kept-marker/SKILL.md\",\"+skills/ignored-ordinary/SKILL.md\",\"-skills/legacy/SKILL.md\"]}",
        },
    };
    for (policies, 0..) |setting, n| {
        try tmp.dir.writeFile(plain, .{ .sub_path = "profile/settings.json", .data = setting.owner });
        try tmp.dir.writeFile(plain, .{ .sub_path = project_settings_path, .data = setting.project });
        StageProbe.reset(owner_dir, project_base, owner_skill_root);
        var current = try Snapshot.load(t.allocator, io, project, owner_dir, opts);
        defer current.deinit();
        for ([_][]const u8{
            "/skill:owner-marker",  "/skill:owner-side-example",     "/skill:owner-nested-example",
            "/skill:blocked-skill", "/skill:project-nested-example", "/skill:ignored-skill",
        }) |name| try StageProbe.noSkill(&current, name);
        try StageProbe.hasBody(&current, "/skill:kept-skill", "Fictional chosen body");
        try StageProbe.hasBody(&current, "/skill:manual-file", "Fictional explicit file");
        try StageProbe.hasBody(&current, "/skill:manual-directory", "Fictional explicit directory");
        try StageProbe.hasBody(&current, "/skill:registered-skill", "Fictional registered body");
        try StageProbe.hasBody(&current, "/skill:declared-only", "Fictional declared body");
        try StageProbe.noSkill(&current, "/skill:agents-legacy");
        try StageProbe.hasBody(&current, "/owner-prompt", "Fictional owner prompt");
        try StageProbe.hasBody(&current, "/project-prompt", "Fictional project prompt");
        try t.expectEqual(@as(usize, 0), StageProbe.owner_marker_stats);
        try t.expectEqual(@as(usize, 0), StageProbe.owner_marker_opens);
        try t.expectEqual(@as(usize, 0), StageProbe.blocked_stats);
        try t.expectEqual(@as(usize, 0), StageProbe.blocked_opens);
        try t.expectEqual(@as(usize, 1), StageProbe.owner_settings);
        try t.expectEqual(@as(usize, 1), StageProbe.project_settings);
        try t.expect(StageProbe.body_follows_settings);
        try StageProbe.noExamples();

        if (n == policies.len - 1) {
            StageProbe.reset(owner_dir, project_base, owner_skill_root);
            StageProbe.fail_project_settings = true;
            try t.expectError(error.AccessDenied, Snapshot.load(t.allocator, io, project, owner_dir, opts));
            try t.expectEqual(@as(usize, 1), StageProbe.project_settings);
            try t.expectEqual(@as(usize, 0), StageProbe.kept_opens);
            try t.expectEqual(@as(usize, 0), StageProbe.blocked_stats);

            try tmp.dir.writeFile(plain, .{ .sub_path = project_settings_path, .data = "{\"skills\":[false]}" });
            StageProbe.reset(owner_dir, project_base, owner_skill_root);
            try t.expectError(error.InvalidConfiguredSkillPath, Snapshot.load(t.allocator, io, project, owner_dir, opts));
            try t.expectEqual(@as(usize, 1), StageProbe.project_settings);
            try t.expectEqual(@as(usize, 0), StageProbe.kept_opens);
            try t.expectEqual(@as(usize, 0), StageProbe.blocked_stats);
            try StageProbe.hasBody(&current, "/skill:kept-skill", "Fictional chosen body");
            try StageProbe.noSkill(&current, "/skill:blocked-skill");
        }
    }

    var untrusted_opts = opts;
    untrusted_opts.trusted = false;
    StageProbe.reset(owner_dir, project_base, owner_skill_root);
    var untrusted = try Snapshot.load(t.allocator, io, project, owner_dir, untrusted_opts);
    defer untrusted.deinit();
    try StageProbe.noSkill(&untrusted, "/skill:kept-skill");
    try StageProbe.noSkill(&untrusted, "/skill:agents-legacy");
    try StageProbe.hasBody(&untrusted, "/skill:registered-skill", "Fictional registered body");
    try t.expectEqual(@as(usize, 0), StageProbe.project_settings);
}

test "trusted working-directory agents skills use the closed project capture" {
    const t = std.testing;
    const plain = t.io;
    const Probe = struct {
        const State = struct {
            base: []const u8 = "",
            agents: []const u8 = "",
            manifest: []const u8 = "",
            base_dir: ?Io.Dir = null,
            settings_dir: ?Io.Dir = null,
            agents_dir: ?Io.Dir = null,
            blocked_dir: ?Io.Dir = null,
            settings_attempts: usize = 0,
            settings_closes: usize = 0,
            manifest_opens: usize = 0,
            agents_opens: usize = 0,
            marker_stats: usize = 0,
            marker_opens: usize = 0,
            flat_stats: usize = 0,
            flat_opens: usize = 0,
            example_probes: usize = 0,
            order_ok: bool = true,
        };
        threadlocal var state: State = .{};

        fn same(dir: Io.Dir, candidate: ?Io.Dir) bool {
            return if (candidate) |known| dir.handle == known.handle else false;
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            const leaf = std.fs.path.basename(path);
            if (eq(leaf, "blocked-examples") and same(dir, state.blocked_dir)) state.example_probes += 1;
            if (eq(path, state.agents)) {
                state.agents_opens += 1;
                if (state.settings_closes != 1 or state.settings_dir != null or state.manifest_opens != 1) state.order_ok = false;
            }
            const opened = try std.testing.io.vtable.dirOpenDir(userdata, dir, path, flags);
            if (eq(path, state.base)) state.base_dir = opened;
            if (eq(path, state.agents)) state.agents_dir = opened;
            if (eq(leaf, "blocked-marker") and same(dir, state.agents_dir)) state.blocked_dir = opened;
            return opened;
        }

        fn closeDirs(userdata: ?*anyopaque, dirs: []const Io.Dir) void {
            for (dirs) |dir| {
                if (same(dir, state.settings_dir)) {
                    state.settings_closes += 1;
                    state.settings_dir = null;
                }
                if (same(dir, state.base_dir)) state.base_dir = null;
                if (same(dir, state.agents_dir)) state.agents_dir = null;
                if (same(dir, state.blocked_dir)) state.blocked_dir = null;
            }
            std.testing.io.vtable.dirClose(userdata, dirs);
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (eq(path, "settings.json") and same(dir, state.base_dir)) {
                state.settings_attempts += 1;
                state.settings_dir = dir;
            }
            if (eq(path, "SKILL.md") and same(dir, state.blocked_dir)) state.marker_stats += 1;
            if (eq(path, "isolated.md") and same(dir, state.agents_dir)) state.flat_stats += 1;
            if (eq(path, "blocked-sibling.md") and same(dir, state.blocked_dir)) state.example_probes += 1;
            return std.testing.io.vtable.dirStatFile(userdata, dir, path, flags);
        }

        fn openFile(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (eq(path, state.manifest)) state.manifest_opens += 1;
            if (eq(path, "SKILL.md") and same(dir, state.blocked_dir)) state.marker_opens += 1;
            if (eq(path, "isolated.md") and same(dir, state.agents_dir)) state.flat_opens += 1;
            if (eq(path, "blocked-sibling.md") and same(dir, state.blocked_dir)) state.example_probes += 1;
            return std.testing.io.vtable.dirOpenFile(userdata, dir, path, flags);
        }

        fn body(snap: *const Snapshot, command: []const u8, expected: []const u8) !void {
            const expanded = (try snap.expand(std.testing.allocator, command, "fixture", "fixture")) orelse return error.TestUnexpectedResult;
            defer std.testing.allocator.free(expanded);
            try std.testing.expect(std.mem.indexOf(u8, expanded, expected) != null);
        }

        fn absent(snap: *const Snapshot, command: []const u8) !void {
            try std.testing.expectError(error.UnknownSkill, snap.expand(std.testing.allocator, command, "fixture", "fixture"));
            for (snap.commands) |candidate| try std.testing.expect(!eq(candidate.name, command[1..]));
        }

        fn write(dir: Io.Dir, name: []const u8, data: []const u8) !void {
            try dir.createDirPath(std.testing.io, std.fs.path.dirname(name).?);
            try dir.writeFile(std.testing.io, .{ .sub_path = name, .data = data });
        }
    };

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const files = [_]struct { path: []const u8, bytes: []const u8 }{
        .{ .path = "work/.agents/skills/blocked-marker/SKILL.md", .bytes = "---\nname: agents-blocked\ndescription: Fictional marker\n---\nFictional explicit marker body" },
        .{ .path = "work/.agents/skills/blocked-marker/blocked-examples/SKILL.md", .bytes = "---\nname: agents-nested\n---\nFictional nested example" },
        .{ .path = "work/.agents/skills/blocked-marker/blocked-sibling.md", .bytes = "---\nname: agents-sibling\ndescription: Fictional example\n---\nFictional sibling example" },
        .{ .path = "work/.agents/skills/kept-marker/SKILL.md", .bytes = "---\nname: agents-kept\n---\nFictional retained agents body" },
        .{ .path = "work/.agents/skills/duplicate/SKILL.md", .bytes = "---\nname: registered-shared\n---\nFictional later collision" },
        .{ .path = "work/.agents/skills/ignored-marker/SKILL.md", .bytes = "---\nname: agents-ignored\n---\nFictional ignored body" },
        .{ .path = "work/.agents/skills/.ignore", .bytes = "ignored-marker/\n" },
        .{ .path = "work/.agents/skills/isolated.md", .bytes = "---\nname: agents-isolated\ndescription: Fictional automatic leaf\n---\nFictional isolated leaf" },
        .{ .path = "work/.pi/skills/pi-control/SKILL.md", .bytes = "---\nname: pi-control\n---\nFictional standard project skill" },
        .{ .path = "work/.pi/prompts/shared-capture.md", .bytes = "Fictional shared project capture" },
        .{ .path = "work/registered/package.json", .bytes = "{\"name\":\"registered-ordinary\",\"pi\":{\"skills\":[\"skills/review/SKILL.md\"]}}" },
        .{ .path = "work/registered/skills/review/SKILL.md", .bytes = "---\nname: registered-shared\n---\nFictional earlier package winner" },
        .{ .path = "profile/skills/isolated.md", .bytes = "---\nname: profile-isolated\ndescription: Fictional owner leaf\n---\nFictional unfiltered owner leaf" },
    };
    for (files) |file| try Probe.write(tmp.dir, file.path, file.bytes);

    const project = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const project_base = try std.fs.path.join(a, &.{ project, ".pi" });
    const agents_root = try std.fs.path.join(a, &.{ project, ".agents", "skills" });
    const registered: packages.Package = .{
        .name = "registered-ordinary",
        .path = try tmp.dir.realPathFileAlloc(plain, "work/registered", a),
    };
    const manifest = try std.fs.path.join(a, &.{ registered.path, "package.json" });
    try tmp.dir.writeFile(plain, .{
        .sub_path = "work/.pi/packages.json",
        .data = try std.json.Stringify.valueAlloc(a, [_]packages.Package{registered}, .{ .emit_null_optional_fields = false }),
    });

    var table = plain.vtable.*;
    table.dirOpenDir = Probe.openDir;
    table.dirClose = Probe.closeDirs;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.openFile;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    const observe: Probe.State = .{ .base = project_base, .agents = agents_root, .manifest = manifest };
    defer Probe.state = .{};
    const opts: Options = .{
        .trusted = true,
        .no_context_files = true,
        .no_default_append_system_prompt = true,
        .system_prompt = "Fictional instructions.",
    };
    const settings_path = "work/.pi/settings.json";
    try tmp.dir.writeFile(plain, .{ .sub_path = settings_path, .data = "{}" });
    Probe.state = observe;
    var current = try Snapshot.load(t.allocator, io, project, profile, opts);
    defer current.deinit();
    try Probe.body(&current, "/skill:agents-blocked", "Fictional explicit marker body");
    try Probe.body(&current, "/skill:registered-shared", "Fictional earlier package winner");
    try t.expectEqual(@as(usize, 1), Probe.state.settings_attempts);
    try t.expectEqual(@as(usize, 1), Probe.state.settings_closes);
    try t.expect(Probe.state.order_ok);

    const conflicts = [_][]const u8{
        "\"-skills/blocked-marker/SKILL.md\",\"+skills/blocked-marker/SKILL.md\"",
        "\"+skills/blocked-marker/SKILL.md\",\"-skills/blocked-marker/SKILL.md\"",
    };
    for (conflicts) |conflict| {
        const settings = try std.fmt.allocPrint(a, "{{\"skills\":[{s},{s}]}}", .{
            conflict,
            "\"!skills/**/SKILL.md\",\"+skills/kept-marker/SKILL.md\",\"+skills/duplicate/SKILL.md\"," ++
                "\"+skills/ignored-marker/SKILL.md\",\"+skills/pi-control/SKILL.md\"," ++
                "\"-elsewhere/skills/kept-marker/SKILL.md\",\"-skills/isolated.md\"",
        });
        try tmp.dir.writeFile(plain, .{ .sub_path = settings_path, .data = settings });
        Probe.state = observe;
        const staged = try Snapshot.load(t.allocator, io, project, profile, opts);
        current.deinit();
        current = staged;
        try Probe.body(&current, "/skill:agents-kept", "Fictional retained agents body");
        try Probe.body(&current, "/skill:registered-shared", "Fictional earlier package winner");
        try Probe.body(&current, "/skill:pi-control", "Fictional standard project skill");
        try Probe.body(&current, "/skill:profile-isolated", "Fictional unfiltered owner leaf");
        try Probe.body(&current, "/shared-capture", "Fictional shared project capture");
        for ([_][]const u8{ "/skill:agents-blocked", "/skill:agents-nested", "/skill:agents-sibling", "/skill:agents-isolated", "/skill:agents-ignored" }) |command| {
            try Probe.absent(&current, command);
        }
        try t.expectEqual(@as(usize, 1), Probe.state.settings_attempts);
        try t.expectEqual(@as(usize, 1), Probe.state.settings_closes);
        try t.expectEqual(@as(usize, 1), Probe.state.agents_opens);
        try t.expectEqual(@as(usize, 1), Probe.state.manifest_opens);
        try t.expectEqual(@as(usize, 0), Probe.state.marker_stats);
        try t.expectEqual(@as(usize, 0), Probe.state.marker_opens);
        try t.expectEqual(@as(usize, 0), Probe.state.flat_stats);
        try t.expectEqual(@as(usize, 0), Probe.state.flat_opens);
        try t.expectEqual(@as(usize, 0), Probe.state.example_probes);
        try t.expect(Probe.state.order_ok);
    }

    var explicit = opts;
    explicit.skill_args = &.{"./.agents/skills/blocked-marker/SKILL.md"};
    Probe.state = observe;
    var manual = try Snapshot.load(t.allocator, io, project, profile, explicit);
    defer manual.deinit();
    try Probe.body(&manual, "/skill:agents-blocked", "Fictional explicit marker body");
    try Probe.absent(&manual, "/skill:agents-nested");

    var untrusted = opts;
    untrusted.trusted = false;
    Probe.state = observe;
    var withheld = try Snapshot.load(t.allocator, io, project, profile, untrusted);
    defer withheld.deinit();
    try Probe.absent(&withheld, "/skill:agents-kept");
    try Probe.absent(&withheld, "/skill:registered-shared");
    try Probe.body(&withheld, "/skill:profile-isolated", "Fictional unfiltered owner leaf");
    try t.expectEqual(@as(usize, 0), Probe.state.settings_attempts);
    try t.expectEqual(@as(usize, 0), Probe.state.agents_opens);

    var disabled = opts;
    disabled.no_skills = true;
    Probe.state = observe;
    var prompts_only = try Snapshot.load(t.allocator, io, project, profile, disabled);
    defer prompts_only.deinit();
    try Probe.body(&prompts_only, "/shared-capture", "Fictional shared project capture");
    try Probe.absent(&prompts_only, "/skill:agents-kept");
    try t.expectEqual(@as(usize, 1), Probe.state.settings_attempts);
    try t.expectEqual(@as(usize, 0), Probe.state.agents_opens);

    try tmp.dir.writeFile(plain, .{ .sub_path = settings_path, .data = "{\"skills\":[false]}" });
    Probe.state = observe;
    try t.expectError(error.InvalidConfiguredSkillPath, Snapshot.load(t.allocator, io, project, profile, opts));
    try t.expectEqual(@as(usize, 1), Probe.state.settings_attempts);
    try t.expectEqual(@as(usize, 1), Probe.state.settings_closes);
    try t.expectEqual(@as(usize, 0), Probe.state.agents_opens);
    try t.expectEqual(@as(usize, 0), Probe.state.manifest_opens);
    try Probe.body(&current, "/skill:agents-kept", "Fictional retained agents body");
    try Probe.absent(&current, "/skill:agents-blocked");
}

test "retained agents skill exclusions charge both existing capacity orders" {
    const t = std.testing;
    const plain = t.io;
    const Boundary = struct {
        const leaves = [_][]const u8{ "zz-first.md", "zz-second.md" };
        const names = [_][]const u8{ "/skill:zz-first", "/skill:zz-second" };
        threadlocal var stats: [2]usize = .{ 0, 0 };
        threadlocal var opens: [2]usize = .{ 0, 0 };

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            for (leaves, 0..) |leaf, i| {
                if (eq(path, leaf)) stats[i] += 1;
            }
            return std.testing.io.vtable.dirStatFile(userdata, dir, path, flags);
        }

        fn openFile(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            for (leaves, 0..) |leaf, i| {
                if (eq(path, leaf)) opens[i] += 1;
            }
            return std.testing.io.vtable.dirOpenFile(userdata, dir, path, flags);
        }
    };

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    try tmp.dir.createDirPath(plain, "work/.pi");
    try tmp.dir.createDirPath(plain, "work/.agents/skills");
    const root = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const bytes = "---\ndescription: Fictional bounded capacity skill\n---\nFictional bounded body";
    for (0..510) |i| {
        const path = try std.fmt.allocPrint(a, "work/.agents/skills/bulk-{d}.md", .{i});
        try tmp.dir.writeFile(plain, .{ .sub_path = path, .data = bytes });
    }
    for (Boundary.leaves) |leaf| {
        const path = try std.fs.path.join(a, &.{ "work/.agents/skills", leaf });
        try tmp.dir.writeFile(plain, .{ .sub_path = path, .data = bytes });
    }

    var table = plain.vtable.*;
    table.dirStatFile = Boundary.stat;
    table.dirOpenFile = Boundary.openFile;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    const opts: Options = .{
        .trusted = true,
        .no_context_files = true,
        .no_prompt_templates = true,
        .no_default_append_system_prompt = true,
        .system_prompt = "Fictional instructions.",
    };

    // The existing scanner sorts flat children before validation; moving the
    // denial between the two fixed names makes both boundary orders exact.
    for (0..2) |overflow| {
        if (overflow != 0) try tmp.dir.writeFile(plain, .{ .sub_path = "work/.agents/skills/bulk-510.md", .data = bytes });
        for (Boundary.leaves, 0..) |denied, index| {
            const json = try std.fmt.allocPrint(a, "{{\"skills\":[\"-skills/{s}\"]}}", .{denied});
            try tmp.dir.writeFile(plain, .{ .sub_path = "work/.pi/settings.json", .data = json });
            Boundary.stats = .{ 0, 0 };
            Boundary.opens = .{ 0, 0 };
            const other = 1 - index;
            if (overflow == 0) {
                var selected = try Snapshot.load(t.allocator, io, root, null, opts);
                defer selected.deinit();
                try t.expectEqual(@as(usize, 511), selected.commands.len);
                try t.expectError(error.UnknownSkill, selected.expand(t.allocator, Boundary.names[index], "fixture", "fixture"));
                const expanded = (try selected.expand(t.allocator, Boundary.names[other], "fixture", "fixture")) orelse return error.TestUnexpectedResult;
                defer t.allocator.free(expanded);
                try t.expect(std.mem.indexOf(u8, expanded, "Fictional bounded body") != null);
            } else {
                try t.expectError(error.TooManySkills, Snapshot.load(t.allocator, io, root, null, opts));
            }
            try t.expectEqual(@as(usize, 0), Boundary.stats[index]);
            try t.expectEqual(@as(usize, 0), Boundary.opens[index]);
            const accepted: usize = if (overflow == 0 or index == 1) 1 else 0;
            try t.expectEqual(accepted, Boundary.stats[other]);
            try t.expectEqual(accepted, Boundary.opens[other]);
        }
    }
}

test "conventional skill folder rules deny exclusive markers before body probes" {
    const t = std.testing;
    const plain = t.io;
    const Probe = struct {
        threadlocal var denied_dirs: [2]?Io.Dir = .{ null, null };
        threadlocal var denied_stats: usize = 0;
        threadlocal var denied_opens: usize = 0;
        threadlocal var nested_probes: usize = 0;
        threadlocal var sibling_probes: usize = 0;

        fn reset() void {
            denied_dirs = .{ null, null };
            denied_stats = 0;
            denied_opens = 0;
            nested_probes = 0;
            sibling_probes = 0;
        }

        fn isDenied(dir: Io.Dir) bool {
            for (denied_dirs) |maybe| {
                if (maybe) |held| if (held.handle == dir.handle) return true;
            }
            return false;
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            const leaf = std.fs.path.basename(path);
            if (eq(leaf, "nested-example")) nested_probes += 1;
            const child = try t.io.vtable.dirOpenDir(userdata, dir, path, flags);
            // A closed handle may be reused by an ordinary allowed directory.
            for (&denied_dirs) |*slot| {
                if (slot.*) |prior| {
                    if (prior.handle == child.handle) slot.* = null;
                }
            }
            if (eq(leaf, "review")) denied_dirs[0] = child;
            if (eq(leaf, "review-blocked")) denied_dirs[1] = child;
            return child;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (eq(path, "SKILL.md") and isDenied(dir)) denied_stats += 1;
            if (eq(path, "side-example.md")) sibling_probes += 1;
            return t.io.vtable.dirStatFile(userdata, dir, path, flags);
        }

        fn openFile(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (eq(path, "SKILL.md") and isDenied(dir)) denied_opens += 1;
            if (eq(path, "side-example.md")) sibling_probes += 1;
            return t.io.vtable.dirOpenFile(userdata, dir, path, flags);
        }

        fn noDeniedBodies() !void {
            try t.expectEqual(@as(usize, 0), denied_stats + denied_opens);
            try t.expectEqual(@as(usize, 0), nested_probes + sibling_probes);
        }

        fn hasBody(snap: *const Snapshot, command: []const u8, expected: []const u8) !void {
            const body = (try snap.expand(t.allocator, command, "fixture", "fixture")) orelse return error.TestUnexpectedResult;
            defer t.allocator.free(body);
            try t.expect(std.mem.indexOf(u8, body, expected) != null);
        }

        fn noSkill(snap: *const Snapshot, command: []const u8) !void {
            try t.expectError(error.UnknownSkill, snap.expand(t.allocator, command, "fixture", "fixture"));
            for (snap.commands) |item| try t.expect(!eq(item.name, command[1..]));
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    for ([_]struct { dir: []const u8, prefix: []const u8 }{
        .{ .dir = "profile", .prefix = "owner" },
        .{ .dir = "work/.pi", .prefix = "project" },
    }) |scope| {
        for ([_][]const u8{ "review", "review-extra", "review-keep", "review-blocked" }) |name| {
            const directory = try std.fmt.allocPrint(a, "{s}/skills/{s}", .{ scope.dir, name });
            try tmp.dir.createDirPath(plain, directory);
            const marker = try std.fmt.allocPrint(a, "{s}/SKILL.md", .{directory});
            const content = try std.fmt.allocPrint(a, "---\nname: {s}-{s}\ndescription: Fictional marker\n---\nFictional {s}-{s} body", .{ scope.prefix, name, scope.prefix, name });
            try tmp.dir.writeFile(plain, .{ .sub_path = marker, .data = content });
        }
        const nested = try std.fmt.allocPrint(a, "{s}/skills/review/nested-example", .{scope.dir});
        try tmp.dir.createDirPath(plain, nested);
        try tmp.dir.writeFile(plain, .{
            .sub_path = try std.fmt.allocPrint(a, "{s}/SKILL.md", .{nested}),
            .data = try std.fmt.allocPrint(a, "---\nname: {s}-nested-example\n---\nFictional nested body", .{scope.prefix}),
        });
        try tmp.dir.writeFile(plain, .{
            .sub_path = try std.fmt.allocPrint(a, "{s}/skills/review/side-example.md", .{scope.dir}),
            .data = try std.fmt.allocPrint(a, "---\nname: {s}-side-example\ndescription: Fictional example\n---\nFictional sibling body", .{scope.prefix}),
        });
    }
    try tmp.dir.createDirPath(plain, "work/manual-review");
    try tmp.dir.writeFile(plain, .{
        .sub_path = "work/manual-review/SKILL.md",
        .data = "---\nname: explicit-review\n---\nFictional explicit review body",
    });
    const owner_setting = "profile/settings.json";
    const project_setting = "work/.pi/settings.json";
    try tmp.dir.writeFile(plain, .{ .sub_path = owner_setting, .data = "{}" });
    try tmp.dir.writeFile(plain, .{ .sub_path = project_setting, .data = "{}" });
    const owner = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenDir = Probe.openDir;
    table.dirOpenFile = Probe.openFile;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    defer Probe.reset();
    const opts: Options = .{
        .trusted = true,
        .no_context_files = true,
        .no_prompt_templates = true,
        .no_default_append_system_prompt = true,
        .system_prompt = "Fictional instructions.",
        .skill_args = &.{"./manual-review"},
    };
    Probe.reset();
    var initial = try Snapshot.load(t.allocator, io, cwd, owner, opts);
    defer initial.deinit();
    // The observer really sees eligible marker opens in both scopes.
    try t.expect(Probe.denied_opens >= 4);
    try t.expectEqual(@as(usize, 0), Probe.nested_probes + Probe.sibling_probes);
    try Probe.hasBody(&initial, "/skill:owner-review", "Fictional owner-review body");
    try Probe.hasBody(&initial, "/skill:project-review", "Fictional project-review body");

    const first = "{\"skills\":[\"!skills/review\",\"!skills/review-keep\",\"+skills/review-keep/SKILL.md\"," ++
        "\"!skills/review-blocked\",\"-skills/review-blocked/SKILL.md\",\"+skills/review-blocked/SKILL.md\"]}";
    const reversed = "{\"skills\":[\"+skills/review-blocked/SKILL.md\",\"-skills/review-blocked/SKILL.md\"," ++
        "\"!skills/review-blocked\",\"+skills/review-keep/SKILL.md\",\"!skills/review-keep\",\"!skills/review\"]}";
    for ([_][]const u8{ first, reversed }, 0..) |policy, n| {
        try tmp.dir.writeFile(plain, .{ .sub_path = owner_setting, .data = policy });
        try tmp.dir.writeFile(plain, .{ .sub_path = project_setting, .data = policy });
        Probe.reset();
        var current = try Snapshot.load(t.allocator, io, cwd, owner, opts);
        defer current.deinit();
        try Probe.noDeniedBodies();
        for ([_][]const u8{
            "/skill:owner-review",         "/skill:project-review",
            "/skill:owner-review-blocked", "/skill:project-review-blocked",
            "/skill:owner-nested-example", "/skill:project-nested-example",
            "/skill:owner-side-example",   "/skill:project-side-example",
        }) |name| try Probe.noSkill(&current, name);
        try Probe.hasBody(&current, "/skill:owner-review-extra", "Fictional owner-review-extra body");
        try Probe.hasBody(&current, "/skill:project-review-extra", "Fictional project-review-extra body");
        try Probe.hasBody(&current, "/skill:owner-review-keep", "Fictional owner-review-keep body");
        try Probe.hasBody(&current, "/skill:project-review-keep", "Fictional project-review-keep body");
        try Probe.hasBody(&current, "/skill:explicit-review", "Fictional explicit review body");
        try Probe.noDeniedBodies();
        if (n == 1) {
            try tmp.dir.writeFile(plain, .{ .sub_path = project_setting, .data = "{\"skills\":[false]}" });
            Probe.reset();
            try t.expectError(error.InvalidConfiguredSkillPath, Snapshot.load(t.allocator, io, cwd, owner, opts));
            try Probe.noDeniedBodies();
            try Probe.hasBody(&current, "/skill:project-review-extra", "Fictional project-review-extra body");
            try Probe.hasBody(&current, "/skill:project-review-keep", "Fictional project-review-keep body");
            try Probe.noSkill(&current, "/skill:project-review");
        }
    }
}

test "conventional skill negative basenames deny bodies and keep the last snapshot" {
    const t = std.testing;
    const plain = t.io;
    const Probe = struct {
        threadlocal var marker_dirs: [2]?Io.Dir = .{ null, null };
        threadlocal var marker_probes: [2]usize = .{ 0, 0 };
        threadlocal var flat_probes: usize = 0;
        threadlocal var example_probes: usize = 0;

        fn reset() void {
            marker_dirs = .{ null, null };
            marker_probes = .{ 0, 0 };
            flat_probes = 0;
            example_probes = 0;
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            const leaf = std.fs.path.basename(path);
            if (eq(leaf, "nested-example")) example_probes += 1;
            const child = try t.io.vtable.dirOpenDir(userdata, dir, path, flags);
            for (&marker_dirs) |*slot| {
                if (slot.*) |prior| {
                    if (prior.handle == child.handle) slot.* = null;
                }
            }
            if (eq(leaf, "review")) marker_dirs[0] = child;
            if (eq(leaf, "other-marker")) marker_dirs[1] = child;
            return child;
        }

        fn record(dir: Io.Dir, path: []const u8) void {
            if (eq(path, "SKILL.md")) {
                for (marker_dirs, 0..) |maybe, index| {
                    if (maybe) |held| if (held.handle == dir.handle) {
                        marker_probes[index] += 1;
                    };
                }
            }
            if (eq(path, "flat-denied.md")) flat_probes += 1;
            if (eq(path, "side-example.md")) example_probes += 1;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            record(dir, path);
            return t.io.vtable.dirStatFile(userdata, dir, path, flags);
        }

        fn openFile(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            record(dir, path);
            return t.io.vtable.dirOpenFile(userdata, dir, path, flags);
        }

        fn hasBody(snap: *const Snapshot, command: []const u8, expected: []const u8) !void {
            const body = (try snap.expand(t.allocator, command, "fixture", "fixture")) orelse return error.TestUnexpectedResult;
            defer t.allocator.free(body);
            try t.expect(std.mem.indexOf(u8, body, expected) != null);
        }

        fn noSkill(snap: *const Snapshot, command: []const u8) !void {
            try t.expectError(error.UnknownSkill, snap.expand(t.allocator, command, "fixture", "fixture"));
            for (snap.commands) |item| try t.expect(!eq(item.name, command[1..]));
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const scopes = [_]struct { dir: []const u8, prefix: []const u8 }{
        .{ .dir = "profile", .prefix = "owner" },
        .{ .dir = "work/.pi", .prefix = "project" },
    };
    for (scopes) |scope| {
        for ([_][]const u8{ "review", "review-extra", "other-marker" }) |name| {
            const directory = try std.fmt.allocPrint(a, "{s}/skills/{s}", .{ scope.dir, name });
            try tmp.dir.createDirPath(plain, directory);
            try tmp.dir.writeFile(plain, .{
                .sub_path = try std.fmt.allocPrint(a, "{s}/SKILL.md", .{directory}),
                .data = try std.fmt.allocPrint(a, "---\nname: {s}-{s}\ndescription: Fictional marker\n---\nFictional {s}-{s} body", .{ scope.prefix, name, scope.prefix, name }),
            });
        }
        for ([_][]const u8{ "flat-denied", "flat-keep", "ordinary" }) |name| {
            try tmp.dir.writeFile(plain, .{
                .sub_path = try std.fmt.allocPrint(a, "{s}/skills/{s}.md", .{ scope.dir, name }),
                .data = try std.fmt.allocPrint(a, "---\nname: {s}-{s}\ndescription: Fictional flat skill\n---\nFictional {s}-{s} body", .{ scope.prefix, name, scope.prefix, name }),
            });
        }
        const example = try std.fmt.allocPrint(a, "{s}/skills/review/nested-example", .{scope.dir});
        try tmp.dir.createDirPath(plain, example);
        try tmp.dir.writeFile(plain, .{
            .sub_path = try std.fmt.allocPrint(a, "{s}/SKILL.md", .{example}),
            .data = try std.fmt.allocPrint(a, "---\nname: {s}-nested-example\n---\nFictional nested example", .{scope.prefix}),
        });
        try tmp.dir.writeFile(plain, .{
            .sub_path = try std.fmt.allocPrint(a, "{s}/skills/review/side-example.md", .{scope.dir}),
            .data = try std.fmt.allocPrint(a, "---\nname: {s}-side-example\n---\nFictional side example", .{scope.prefix}),
        });
    }
    try tmp.dir.createDirPath(plain, "work/manual-review");
    try tmp.dir.writeFile(plain, .{ .sub_path = "work/manual-review/SKILL.md", .data = "---\nname: explicit-review\n---\nFictional explicit body" });
    const owner_setting = "profile/settings.json";
    const project_setting = "work/.pi/settings.json";
    try tmp.dir.writeFile(plain, .{ .sub_path = owner_setting, .data = "{}" });
    try tmp.dir.writeFile(plain, .{ .sub_path = project_setting, .data = "{}" });
    const owner = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenDir = Probe.openDir;
    table.dirOpenFile = Probe.openFile;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    defer Probe.reset();
    const opts: Options = .{
        .trusted = true,
        .no_context_files = true,
        .no_prompt_templates = true,
        .no_default_append_system_prompt = true,
        .system_prompt = "Fictional instructions.",
        .skill_args = &.{"./manual-review"},
    };
    Probe.reset();
    var initial = try Snapshot.load(t.allocator, io, cwd, owner, opts);
    defer initial.deinit();
    try t.expect(Probe.marker_probes[0] >= 2 and Probe.marker_probes[1] >= 2 and Probe.flat_probes >= 2);
    try t.expectEqual(@as(usize, 0), Probe.example_probes);
    try Probe.hasBody(&initial, "/skill:owner-flat-denied", "Fictional owner-flat-denied body");
    try Probe.hasBody(&initial, "/skill:project-other-marker", "Fictional project-other-marker body");

    const policies = [_][]const u8{
        "{\"skills\":[\"!review\",\"!flat-denied.md\",\"!flat-keep.md\",\"+skills/flat-keep.md\"]}",
        "{\"skills\":[\"!SKILL.md\",\"+skills/review-extra/SKILL.md\",\"+skills/review/SKILL.md\",\"-skills/review/SKILL.md\",\"!flat-denied.md\"]}",
        "{\"skills\":[\"!flat-denied.md\",\"-skills/review/SKILL.md\",\"+skills/review/SKILL.md\",\"+skills/review-extra/SKILL.md\",\"!SKILL.md\"]}",
    };
    for (policies, 0..) |policy, index| {
        try tmp.dir.writeFile(plain, .{ .sub_path = owner_setting, .data = policy });
        try tmp.dir.writeFile(plain, .{ .sub_path = project_setting, .data = policy });
        Probe.reset();
        var current = try Snapshot.load(t.allocator, io, cwd, owner, opts);
        defer current.deinit();
        try t.expectEqual(@as(usize, 0), Probe.marker_probes[0] + Probe.flat_probes + Probe.example_probes);
        if (index == 0) {
            try t.expect(Probe.marker_probes[1] >= 2);
        } else try t.expectEqual(@as(usize, 0), Probe.marker_probes[1]);
        for (scopes) |scope| {
            for ([_][]const u8{ "review", "flat-denied", "nested-example", "side-example" }) |name| {
                try Probe.noSkill(&current, try std.fmt.allocPrint(a, "/skill:{s}-{s}", .{ scope.prefix, name }));
            }
            for ([_][]const u8{ "review-extra", "ordinary", "flat-keep" }) |name| {
                try Probe.hasBody(&current, try std.fmt.allocPrint(a, "/skill:{s}-{s}", .{ scope.prefix, name }), try std.fmt.allocPrint(a, "Fictional {s}-{s} body", .{ scope.prefix, name }));
            }
            const other = try std.fmt.allocPrint(a, "/skill:{s}-other-marker", .{scope.prefix});
            if (index == 0) {
                try Probe.hasBody(&current, other, try std.fmt.allocPrint(a, "Fictional {s}-other-marker body", .{scope.prefix}));
            } else try Probe.noSkill(&current, other);
        }
        try Probe.hasBody(&current, "/skill:explicit-review", "Fictional explicit body");
        try t.expectEqual(@as(usize, 0), Probe.marker_probes[0] + Probe.flat_probes + Probe.example_probes);
        if (index != 0) try t.expectEqual(@as(usize, 0), Probe.marker_probes[1]);
        if (index == policies.len - 1) {
            var untrusted = opts;
            untrusted.trusted = false;
            Probe.reset();
            var personal_only = try Snapshot.load(t.allocator, io, cwd, owner, untrusted);
            defer personal_only.deinit();
            try Probe.hasBody(&personal_only, "/skill:owner-review-extra", "Fictional owner-review-extra body");
            try Probe.noSkill(&personal_only, "/skill:project-review-extra");
            try t.expectEqual(@as(usize, 0), Probe.marker_probes[0] + Probe.marker_probes[1] + Probe.flat_probes + Probe.example_probes);
            try tmp.dir.writeFile(plain, .{ .sub_path = project_setting, .data = "{\"skills\":[false]}" });
            Probe.reset();
            try t.expectError(error.InvalidConfiguredSkillPath, Snapshot.load(t.allocator, io, cwd, owner, opts));
            try t.expectEqual(@as(usize, 0), Probe.marker_probes[0] + Probe.marker_probes[1] + Probe.flat_probes + Probe.example_probes);
            try Probe.hasBody(&current, "/skill:project-review-extra", "Fictional project-review-extra body");
            try Probe.hasBody(&current, "/skill:project-ordinary", "Fictional project-ordinary body");
            try Probe.noSkill(&current, "/skill:project-review");
            try Probe.noSkill(&current, "/skill:project-other-marker");
        }
    }
}

test "configured skill directory children apply negative basename rules before probes" {
    const t = std.testing;
    const plain = t.io;
    const Probe = struct {
        threadlocal var review_dirs: usize = 0;
        threadlocal var other_dirs: usize = 0;
        threadlocal var flat_stats: usize = 0;
        threadlocal var example_probes: usize = 0;
        threadlocal var block_review = false;
        threadlocal var block_other = false;
        threadlocal var block_flat = false;

        fn reset(review: bool, other: bool, flat: bool) void {
            review_dirs = 0;
            other_dirs = 0;
            flat_stats = 0;
            example_probes = 0;
            block_review = review;
            block_other = other;
            block_flat = flat;
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            const leaf = std.fs.path.basename(path);
            if (eq(leaf, "review")) {
                review_dirs += 1;
                if (block_review) return error.AccessDenied;
            }
            if (eq(leaf, "other-marker")) {
                other_dirs += 1;
                if (block_other) return error.AccessDenied;
            }
            if (eq(leaf, "nested-example")) example_probes += 1;
            return t.io.vtable.dirOpenDir(userdata, dir, path, flags);
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            const leaf = std.fs.path.basename(path);
            if (eq(leaf, "review")) {
                review_dirs += 1;
                if (block_review) return error.AccessDenied;
            }
            if (eq(leaf, "other-marker")) {
                other_dirs += 1;
                if (block_other) return error.AccessDenied;
            }
            if (eq(leaf, "flat-denied.md")) {
                flat_stats += 1;
                if (block_flat) return error.AccessDenied;
            }
            if (eq(leaf, "side-example.md")) example_probes += 1;
            return t.io.vtable.dirStatFile(userdata, dir, path, flags);
        }

        fn hasBody(snap: *const Snapshot, command: []const u8, expected: []const u8) !void {
            const body = (try snap.expand(t.allocator, command, "fixture", "fixture")) orelse return error.TestUnexpectedResult;
            defer t.allocator.free(body);
            try t.expect(std.mem.indexOf(u8, body, expected) != null);
        }

        fn noSkill(snap: *const Snapshot, command: []const u8) !void {
            try t.expectError(error.UnknownSkill, snap.expand(t.allocator, command, "fixture", "fixture"));
            for (snap.commands) |item| try t.expect(!eq(item.name, command[1..]));
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const scopes = [_]struct { dir: []const u8, prefix: []const u8 }{
        .{ .dir = "profile", .prefix = "owner" },
        .{ .dir = "work/.pi", .prefix = "project" },
    };
    for (scopes) |scope| {
        for ([_][]const u8{ "review", "review-extra", "other-marker" }) |name| {
            const directory = try std.fmt.allocPrint(a, "{s}/training/{s}", .{ scope.dir, name });
            try tmp.dir.createDirPath(plain, directory);
            try tmp.dir.writeFile(plain, .{
                .sub_path = try std.fmt.allocPrint(a, "{s}/SKILL.md", .{directory}),
                .data = try std.fmt.allocPrint(a, "---\nname: {s}-{s}\ndescription: Fictional marker\n---\nFictional {s}-{s} body", .{ scope.prefix, name, scope.prefix, name }),
            });
        }
        for ([_][]const u8{ "flat-denied", "flat-keep", "ordinary" }) |name| {
            try tmp.dir.writeFile(plain, .{
                .sub_path = try std.fmt.allocPrint(a, "{s}/training/{s}.md", .{ scope.dir, name }),
                .data = try std.fmt.allocPrint(a, "---\nname: {s}-{s}\ndescription: Fictional flat skill\n---\nFictional {s}-{s} body", .{ scope.prefix, name, scope.prefix, name }),
            });
        }
        const example = try std.fmt.allocPrint(a, "{s}/training/review/nested-example", .{scope.dir});
        try tmp.dir.createDirPath(plain, example);
        try tmp.dir.writeFile(plain, .{
            .sub_path = try std.fmt.allocPrint(a, "{s}/SKILL.md", .{example}),
            .data = try std.fmt.allocPrint(a, "---\nname: {s}-nested-example\n---\nFictional nested example", .{scope.prefix}),
        });
        try tmp.dir.writeFile(plain, .{
            .sub_path = try std.fmt.allocPrint(a, "{s}/training/review/side-example.md", .{scope.dir}),
            .data = try std.fmt.allocPrint(a, "---\nname: {s}-side-example\n---\nFictional side example", .{scope.prefix}),
        });
        try tmp.dir.createDirPath(plain, try std.fmt.allocPrint(a, "{s}/explicit/isolated", .{scope.dir}));
        try tmp.dir.writeFile(plain, .{
            .sub_path = try std.fmt.allocPrint(a, "{s}/explicit/isolated/SKILL.md", .{scope.dir}),
            .data = try std.fmt.allocPrint(a, "---\nname: {s}-explicit\n---\nFictional {s} named FILE body", .{ scope.prefix, scope.prefix }),
        });
    }
    try tmp.dir.createDirPath(plain, "work/manual-cli");
    try tmp.dir.writeFile(plain, .{ .sub_path = "work/manual-cli/SKILL.md", .data = "---\nname: explicit-cli\n---\nFictional CLI body" });
    const owner_setting = "profile/settings.json";
    const project_setting = "work/.pi/settings.json";
    const initial_policy = "{\"skills\":[\"training\",\"explicit/isolated/SKILL.md\"]}";
    try tmp.dir.writeFile(plain, .{ .sub_path = owner_setting, .data = initial_policy });
    try tmp.dir.writeFile(plain, .{ .sub_path = project_setting, .data = initial_policy });
    const owner = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenDir = Probe.openDir;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    defer Probe.reset(false, false, false);
    const opts: Options = .{
        .trusted = true,
        .no_context_files = true,
        .no_prompt_templates = true,
        .no_default_append_system_prompt = true,
        .system_prompt = "Fictional instructions.",
        .skill_args = &.{"./manual-cli"},
    };
    Probe.reset(false, false, false);
    var initial = try Snapshot.load(t.allocator, io, cwd, owner, opts);
    defer initial.deinit();
    try t.expect(Probe.review_dirs >= 2 and Probe.other_dirs >= 2 and Probe.flat_stats >= 2);
    try t.expectEqual(@as(usize, 0), Probe.example_probes);
    try Probe.hasBody(&initial, "/skill:owner-review", "Fictional owner-review body");
    try Probe.hasBody(&initial, "/skill:project-flat-denied", "Fictional project-flat-denied body");
    const policies = [_][]const u8{
        "{\"skills\":[\"training\",\"explicit/isolated/SKILL.md\",\"!review\",\"!flat-denied.md\",\"!flat-keep.md\",\"+training/flat-keep.md\"]}",
        "{\"skills\":[\"training\",\"explicit/isolated/SKILL.md\",\"!SKILL.md\",\"+training/review-extra/SKILL.md\",\"!flat-denied.md\"]}",
        "{\"skills\":[\"training\",\"explicit/isolated/SKILL.md\",\"!flat-denied.md\",\"+training/review-extra/SKILL.md\",\"!SKILL.md\"]}",
        "{\"skills\":[\"training\",\"explicit/isolated/SKILL.md\",\"!SKILL.md\",\"!flat-keep.md\",\"-training/review/SKILL.md\",\"+training/review/SKILL.md\",\"-training/flat-denied.md\",\"+training/flat-denied.md\",\"+training/review-extra/SKILL.md\",\"+training/flat-keep.md\"]}",
        "{\"skills\":[\"training\",\"explicit/isolated/SKILL.md\",\"+training/flat-keep.md\",\"+training/review-extra/SKILL.md\",\"+training/flat-denied.md\",\"-training/flat-denied.md\",\"+training/review/SKILL.md\",\"-training/review/SKILL.md\",\"!flat-keep.md\",\"!SKILL.md\"]}",
    };
    for (policies, 0..) |policy, index| {
        try tmp.dir.writeFile(plain, .{ .sub_path = owner_setting, .data = policy });
        try tmp.dir.writeFile(plain, .{ .sub_path = project_setting, .data = policy });
        Probe.reset(true, index != 0, true);
        var current = try Snapshot.load(t.allocator, io, cwd, owner, opts);
        defer current.deinit();
        try t.expectEqual(@as(usize, 0), Probe.review_dirs + Probe.flat_stats + Probe.example_probes);
        if (index == 0) {
            try t.expect(Probe.other_dirs >= 2);
        } else try t.expectEqual(@as(usize, 0), Probe.other_dirs);
        for (scopes) |scope| {
            for ([_][]const u8{ "review", "flat-denied", "nested-example", "side-example" }) |name| {
                try Probe.noSkill(&current, try std.fmt.allocPrint(a, "/skill:{s}-{s}", .{ scope.prefix, name }));
            }
            for ([_][]const u8{ "review-extra", "ordinary", "flat-keep" }) |name| {
                try Probe.hasBody(&current, try std.fmt.allocPrint(a, "/skill:{s}-{s}", .{ scope.prefix, name }), try std.fmt.allocPrint(a, "Fictional {s}-{s} body", .{ scope.prefix, name }));
            }
            const other = try std.fmt.allocPrint(a, "/skill:{s}-other-marker", .{scope.prefix});
            if (index == 0) {
                try Probe.hasBody(&current, other, try std.fmt.allocPrint(a, "Fictional {s}-other-marker body", .{scope.prefix}));
            } else try Probe.noSkill(&current, other);
            // Direct configured FILE declarations do not acquire the
            // enumerated directory child's additional negative keys.
            try Probe.hasBody(&current, try std.fmt.allocPrint(a, "/skill:{s}-explicit", .{scope.prefix}), try std.fmt.allocPrint(a, "Fictional {s} named FILE body", .{scope.prefix}));
        }
        try Probe.hasBody(&current, "/skill:explicit-cli", "Fictional CLI body");
        try t.expectEqual(@as(usize, 0), Probe.review_dirs + Probe.flat_stats + Probe.example_probes);
        if (index != 0) try t.expectEqual(@as(usize, 0), Probe.other_dirs);
        if (index == policies.len - 1) {
            var untrusted = opts;
            untrusted.trusted = false;
            Probe.reset(true, true, true);
            var personal_only = try Snapshot.load(t.allocator, io, cwd, owner, untrusted);
            defer personal_only.deinit();
            try Probe.hasBody(&personal_only, "/skill:owner-review-extra", "Fictional owner-review-extra body");
            try Probe.noSkill(&personal_only, "/skill:project-review-extra");
            try t.expectEqual(@as(usize, 0), Probe.review_dirs + Probe.other_dirs + Probe.flat_stats + Probe.example_probes);
            try tmp.dir.writeFile(plain, .{ .sub_path = project_setting, .data = "{\"skills\":[\"training\",false]}" });
            Probe.reset(true, true, true);
            try t.expectError(error.InvalidConfiguredSkillPath, Snapshot.load(t.allocator, io, cwd, owner, opts));
            try t.expectEqual(@as(usize, 0), Probe.review_dirs + Probe.other_dirs + Probe.flat_stats + Probe.example_probes);
            try Probe.hasBody(&current, "/skill:project-review-extra", "Fictional project-review-extra body");
            try Probe.hasBody(&current, "/skill:project-explicit", "Fictional project named FILE body");
            try Probe.noSkill(&current, "/skill:project-review");
        }
    }
}

test "profile skill members intersect literal declarations before member I/O" {
    const t = std.testing;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var absolute: [Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = absolute[0..try tmp.dir.realPath(plain, &absolute)];
    const profile = try std.fs.path.join(a, &.{ cwd, "profile" });
    const root = try std.fs.path.join(a, &.{ profile, "pkg" });

    const Probe = struct {
        const Phase = enum { allow, prompts_only, no_package };
        threadlocal var phase: Phase = .allow;
        threadlocal var trips: usize = 0;
        threadlocal var implicit_base: []const u8 = "";

        fn reject(denied: bool) bool {
            if (denied) trips += 1;
            return denied;
        }
        fn refused(path: []const u8) bool {
            const leaf = std.fs.path.basename(path);
            return reject(eq(path, implicit_base) or eq(leaf, "deny-dir") or eq(leaf, "denied-skill.md") or
                eq(leaf, "undeclared-skill.md") or eq(leaf, "excluded-skill.md") or
                std.ascii.eqlIgnoreCase(leaf, "case-sensitive-skill.md") or eq(leaf, "denied-prompt.md") or
                (phase != .allow and eq(leaf, "kit")) or (phase == .no_package and eq(leaf, "package.json")));
        }
        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (refused(path)) return error.AccessDenied;
            return std.testing.io.vtable.dirStatFile(userdata, dir, path, opts);
        }
        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (refused(path)) return error.AccessDenied;
            return std.testing.io.vtable.dirOpenFile(userdata, dir, path, opts);
        }
        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (refused(path) or reject(eq(std.fs.path.basename(path), "folder.md"))) return error.AccessDenied;
            return std.testing.io.vtable.dirOpenDir(userdata, dir, path, opts);
        }
    };

    for ([_][]const u8{ "profile/pkg/kit/beacon", "profile/pkg/kit/folder.md", "profile/pkg/deny-dir", "profile/pkg/prompts", ".pi" }) |dir|
        try tmp.dir.createDirPath(plain, dir);
    const pkg = packages.Package{ .name = "fixture", .path = root, .excluded_skills = &.{"kit/excluded-skill.md"} };
    try tmp.dir.writeFile(plain, .{
        .sub_path = "profile/packages.json",
        .data = try std.json.Stringify.valueAlloc(a, [_]packages.Package{pkg}, .{ .emit_null_optional_fields = false }),
    });
    try tmp.dir.writeFile(plain, .{
        .sub_path = "profile/pkg/package.json",
        .data = "{\"name\":\"fixture\",\"pi\":{\"skills\":[\"./kit/beacon/SKILL.md\",\"kit/flat.md\",\"kit/denied-skill.md\",\"kit/excluded-skill.md\",\"kit/case-sensitive-skill.md\",\"kit/folder.md\",\"deny-dir\"],\"prompts\":[\"prompts/visible.md\",\"prompts/denied-prompt.md\"]}}",
    });
    try tmp.dir.writeFile(plain, .{
        .sub_path = "profile/settings.json",
        .data = "{\"packages\":[{\"source\":\"./pkg\",\"skills\":[\"kit/beacon/SKILL.md\",\"./kit/flat.md\",\"kit/folder.md\",\"kit/undeclared-skill.md\",\"kit/excluded-skill.md\",\"kit/CASE-SENSITIVE-SKILL.md\"],\"prompts\":[\"prompts/visible.md\"]}]}",
    });
    try tmp.dir.writeFile(plain, .{ .sub_path = "profile/pkg/kit/beacon/SKILL.md", .data = "---\ndescription: owned named skill\n---\nfictional" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "profile/pkg/kit/flat.md", .data = "---\ndescription: owned flat skill\n---\nfictional" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "profile/pkg/prompts/visible.md", .data = "fictional admitted prompt" });
    for ([_][]const u8{
        "profile/pkg/kit/denied-skill.md",         "profile/pkg/kit/undeclared-skill.md", "profile/pkg/kit/excluded-skill.md",
        "profile/pkg/kit/case-sensitive-skill.md", "profile/pkg/kit/folder.md/SKILL.md",  "profile/pkg/deny-dir/SKILL.md",
        "profile/pkg/prompts/denied-prompt.md",
    }) |path| try tmp.dir.writeFile(plain, .{ .sub_path = path, .data = "\xff" });

    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.open;
    table.dirOpenDir = Probe.openDir;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    Probe.phase = .allow;
    Probe.trips = 0;
    Probe.implicit_base = try std.fs.path.join(a, &.{ root, "skills" });
    defer {
        Probe.phase = .allow;
        Probe.trips = 0;
        Probe.implicit_base = "";
    }
    const opts = Options{ .no_context_files = true };
    var picked = try Snapshot.load(t.allocator, io, cwd, profile, opts);
    defer picked.deinit();
    try t.expectEqual(@as(usize, 3), picked.commands.len);
    try t.expectEqualStrings("skill:beacon", picked.commands[0].name);
    try t.expectEqualStrings("skill:flat", picked.commands[1].name);
    try t.expectEqualStrings("visible", picked.commands[2].name);
    for (picked.commands) |item| try t.expectEqualStrings("user", item.sourceInfo.scope);

    Probe.phase = .prompts_only;
    try tmp.dir.writeFile(plain, .{
        .sub_path = "profile/settings.json",
        .data = "{\"packages\":[{\"source\":\"./pkg\",\"skills\":[],\"prompts\":[\"prompts/visible.md\"]}]}",
    });
    var prompts_only = try Snapshot.load(t.allocator, io, cwd, profile, opts);
    defer prompts_only.deinit();
    try t.expectEqual(@as(usize, 1), prompts_only.commands.len);
    try t.expectEqualStrings("visible", prompts_only.commands[0].name);

    Probe.phase = .no_package;
    try tmp.dir.writeFile(plain, .{ .sub_path = "profile/settings.json", .data = "{\"packages\":[{\"source\":\"./pkg\",\"skills\":[],\"prompts\":[]}]}" });
    var neither = try Snapshot.load(t.allocator, io, cwd, profile, opts);
    defer neither.deinit();
    try t.expectEqual(@as(usize, 0), neither.commands.len);

    var tombstone = pkg;
    tombstone.skills_enabled = false;
    tombstone.prompts_enabled = false;
    try tmp.dir.writeFile(plain, .{
        .sub_path = ".pi/packages.json",
        .data = try std.json.Stringify.valueAlloc(a, [_]packages.Package{tombstone}, .{ .emit_null_optional_fields = false }),
    });
    try tmp.dir.writeFile(plain, .{
        .sub_path = "profile/settings.json",
        .data = "{\"packages\":[{\"source\":\"./pkg\",\"skills\":[\"kit/beacon/SKILL.md\"],\"prompts\":[\"prompts/visible.md\"]}]}",
    });
    var trusted = try Snapshot.load(t.allocator, io, cwd, profile, .{ .trusted = true, .no_context_files = true });
    defer trusted.deinit();
    try t.expectEqual(@as(usize, 0), trusted.commands.len);

    // A manifest with no pi declarations may not activate implicit skill
    // discovery when a profile supplies an exact filter.
    Probe.phase = .allow;
    try tmp.dir.writeFile(plain, .{ .sub_path = "profile/pkg/package.json", .data = "{\"name\":\"fixture\"}" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "profile/settings.json", .data = "{\"packages\":[{\"source\":\"./pkg\",\"skills\":[\"skills/default.md\"],\"prompts\":[]}]}" });
    var implicit = try Snapshot.load(t.allocator, io, cwd, profile, opts);
    defer implicit.deinit();
    try t.expectEqual(@as(usize, 0), implicit.commands.len);
    try t.expectEqual(@as(usize, 0), Probe.trips);

    try t.expectError(error.InvalidPackageSkillPath, package_selection.parse(t.allocator, "{\"packages\":[{\"source\":\"./pkg\",\"skills\":[\"kit/*.md\"]}]}", profile));
    try t.expectError(error.DuplicatePackageSkillPath, package_selection.parse(t.allocator, "{\"packages\":[{\"source\":\"./pkg\",\"skills\":[\"kit/flat.md\",\"./kit/flat.md\"]}]}", profile));
}

test "marked explicit prompt path includes the exact cap without widening registered files" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = std.heap.ArenaAllocator.init(t.allocator);
    defer fixture.deinit();
    const a = fixture.allocator();

    const leaf = "registered/prompts/route-boundary.md";
    for ([_][]const u8{ "work", "profile", "registered/prompts" }) |dir|
        try tmp.dir.createDirPath(io, dir);
    const cwd = try tmp.dir.realPathFileAlloc(io, "work", a);
    const profile = try tmp.dir.realPathFileAlloc(io, "profile", a);
    const root = try tmp.dir.realPathFileAlloc(io, "registered", a);
    const path = try std.fs.path.resolve(a, &.{ root, "prompts", "route-boundary.md" });
    try t.expect(pathArg(path));
    try t.expect(ownedExplicitParts(cwd, path) == null);

    const row = packages.Package{ .name = "route-boundary-fixture", .path = root };
    try tmp.dir.writeFile(io, .{
        .sub_path = "profile/packages.json",
        .data = try std.json.Stringify.valueAlloc(a, [_]packages.Package{row}, .{ .emit_null_optional_fields = false }),
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "registered/package.json",
        .data = "{\"name\":\"route-boundary-fixture\",\"pi\":{\"prompts\":[\"prompts/route-boundary.md\"]}}",
    });

    const cap = 512 * 1024;
    const body = try a.alloc(u8, cap + 1);
    @memset(body, 'p');
    const registered: Options = .{
        .no_skills = true,
        .no_context_files = true,
        .no_default_append_system_prompt = true,
        .system_prompt = "Fictional system",
    };
    try tmp.dir.writeFile(io, .{ .sub_path = leaf, .data = body[0 .. cap - 1] });
    {
        var old = try Snapshot.load(t.allocator, io, cwd, profile, registered);
        defer old.deinit();
        try t.expectEqual(@as(usize, 1), old.commands.len);
        try t.expectEqual(@as(usize, 1), old.templates.len);
        try t.expectEqualStrings("route-boundary", old.commands[0].name);
        try t.expectEqualStrings(row.name, old.commands[0].sourceInfo.source);
        try t.expectEqualStrings("user", old.commands[0].sourceInfo.scope);
        try t.expect(std.mem.eql(u8, body[0 .. cap - 1], old.templates[0].content));
    }

    const marked: Options = .{
        .no_skills = true,
        .no_prompt_templates = true,
        .no_context_files = true,
        .no_default_append_system_prompt = true,
        .system_prompt = "Fictional system",
        .template_args = &.{path},
    };
    try tmp.dir.writeFile(io, .{ .sub_path = leaf, .data = body[0..cap] });
    var selected = try Snapshot.load(t.allocator, io, cwd, null, marked);
    defer selected.deinit();
    try t.expectEqual(@as(usize, 1), selected.commands.len);
    try t.expectEqual(@as(usize, 1), selected.templates.len);
    try t.expectEqualStrings("route-boundary", selected.commands[0].name);
    try t.expectEqualStrings("temporary", selected.commands[0].sourceInfo.scope);
    try t.expectEqualStrings(path, selected.commands[0].sourceInfo.path);
    try t.expect(std.mem.eql(u8, body[0..cap], selected.templates[0].content));
    try t.expectError(error.StreamTooLong, prompts.loadFile(t.allocator, io, path));
    try t.expectError(error.StreamTooLong, Snapshot.load(t.allocator, io, cwd, profile, registered));

    body[cap - 1] = 0xff;
    try tmp.dir.writeFile(io, .{ .sub_path = leaf, .data = body });
    try t.expectError(error.StreamTooLong, Snapshot.load(t.allocator, io, cwd, null, marked));
    try tmp.dir.writeFile(io, .{ .sub_path = leaf, .data = body[0..cap] });
    try t.expectError(error.InvalidMarkdown, Snapshot.load(t.allocator, io, cwd, null, marked));
    try t.expectEqual(@as(u8, 'p'), selected.templates[0].content[cap - 1]);
}

test "typed palette presence prevents registered empty-pi Markdown fallback" {
    const t = std.testing;
    const plain = t.io;
    const TypedProbe = struct {
        threadlocal var personal_path: []const u8 = "";
        threadlocal var project_path: []const u8 = "";
        threadlocal var untyped_path: []const u8 = "";
        threadlocal var personal_stats: usize = 0;
        threadlocal var project_stats: usize = 0;
        threadlocal var untyped_stats: usize = 0;
        threadlocal var palette_stats: usize = 0;
        threadlocal var prompt_paths: [3][]const u8 = .{ "", "", "" };
        threadlocal var prompt_stats: [3]usize = .{ 0, 0, 0 };

        fn reset(personal: []const u8, project: []const u8, untyped: []const u8, tracked_prompts: [3][]const u8) void {
            personal_path = personal;
            project_path = project;
            untyped_path = untyped;
            personal_stats = 0;
            project_stats = 0;
            untyped_stats = 0;
            palette_stats = 0;
            prompt_paths = tracked_prompts;
            prompt_stats = .{ 0, 0, 0 };
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (eq(path, personal_path)) personal_stats += 1;
            if (eq(path, project_path)) project_stats += 1;
            if (eq(path, untyped_path)) untyped_stats += 1;
            if (eq(std.fs.path.basename(path), "typed-choice.json")) palette_stats += 1;
            for (prompt_paths, &prompt_stats) |candidate, *count| {
                if (eq(path, candidate)) count.* += 1;
            }
            return std.testing.io.vtable.dirStatFile(userdata, dir, path, options);
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const rows = [_]struct { relative: []const u8, label: []const u8 }{
        .{ .relative = "profile/personal-palette", .label = "personal-palette-witness" },
        .{ .relative = "work/project-palette", .label = "project-palette-witness" },
        .{ .relative = "work/ordinary", .label = "untyped-ordinary-witness" },
    };
    const EmptyPi = struct {};
    var registered: [rows.len]packages.Package = undefined;
    for (rows, &registered) |row, *pkg| {
        const leaf = try std.fs.path.join(a, &.{ row.relative, "skills", "owned" });
        try tmp.dir.createDirPath(plain, leaf);
        pkg.* = .{
            .name = row.label,
            .path = try tmp.dir.realPathFileAlloc(plain, row.relative, a),
        };
        try tmp.dir.writeFile(plain, .{
            .sub_path = try std.fs.path.join(a, &.{ row.relative, "package.json" }),
            .data = try std.json.Stringify.valueAlloc(a, .{ .name = row.label, .pi = EmptyPi{} }, .{}),
        });
        try tmp.dir.writeFile(plain, .{
            .sub_path = try std.fs.path.join(a, &.{ leaf, "SKILL.md" }),
            .data = try std.fmt.allocPrint(a, "---\nname: {s}\ndescription: Fictional owned skill\n---\nFictional body for {s}", .{ row.label, row.label }),
        });
        const prompt_dir = try std.fs.path.join(a, &.{ row.relative, "prompts" });
        try tmp.dir.createDirPath(plain, prompt_dir);
        const filename = try std.fmt.allocPrint(a, "{s}.md", .{row.label});
        try tmp.dir.writeFile(plain, .{
            .sub_path = try std.fs.path.join(a, &.{ prompt_dir, filename }),
            .data = "Fictional registered prompt $1",
        });
    }
    try tmp.dir.createDirPath(plain, "work/.pi");
    try tmp.dir.writeFile(plain, .{
        .sub_path = "profile/packages.json",
        .data = try std.json.Stringify.valueAlloc(a, registered[0..1], .{ .emit_null_optional_fields = false }),
    });
    try tmp.dir.writeFile(plain, .{
        .sub_path = "work/.pi/packages.json",
        .data = try std.json.Stringify.valueAlloc(a, registered[1..], .{ .emit_null_optional_fields = false }),
    });
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const project = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const personal_skills = try std.fs.path.join(a, &.{ registered[0].path, "skills" });
    const project_skills = try std.fs.path.join(a, &.{ registered[1].path, "skills" });
    const ordinary_skills = try std.fs.path.join(a, &.{ registered[2].path, "skills" });
    const registered_prompt_paths = [3][]const u8{
        try std.fs.path.join(a, &.{ registered[0].path, "prompts" }),
        try std.fs.path.join(a, &.{ registered[1].path, "prompts" }),
        try std.fs.path.join(a, &.{ registered[2].path, "prompts" }),
    };
    const personal_source = try std.fmt.allocPrint(a, "path:{s}", .{registered[0].path});
    const project_source = try std.fmt.allocPrint(a, "path:{s}", .{registered[1].path});
    const PaletteChoice = struct { source: []const u8, themes: []const []const u8 };

    var table = plain.vtable.*;
    table.dirStatFile = TypedProbe.stat;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    defer TypedProbe.reset("", "", "", .{ "", "", "" });
    const opts: Options = .{
        .trusted = true,
        .no_context_files = true,
        .project_package_member_filters = true,
        .project_package_palette_filters = true,
        .no_default_append_system_prompt = true,
        .system_prompt = "Fictional instructions.",
    };
    for ([_][]const []const u8{ &.{"palettes/typed-choice.json"}, &.{} }) |members| {
        try tmp.dir.writeFile(plain, .{
            .sub_path = "profile/settings.json",
            .data = try std.json.Stringify.valueAlloc(a, .{ .packages = [_]PaletteChoice{.{ .source = personal_source, .themes = members }} }, .{}),
        });
        try tmp.dir.writeFile(plain, .{
            .sub_path = "work/.pi/settings.json",
            .data = try std.json.Stringify.valueAlloc(a, .{ .packages = [_]PaletteChoice{.{ .source = project_source, .themes = members }} }, .{}),
        });
        TypedProbe.reset(personal_skills, project_skills, ordinary_skills, registered_prompt_paths);
        var candidate = try Snapshot.load(t.allocator, io, project, profile, opts);
        defer candidate.deinit();
        try t.expectEqual(@as(usize, 2), candidate.commands.len);
        try t.expectEqualStrings("skill:untyped-ordinary-witness", candidate.commands[0].name);
        try t.expectEqualStrings("untyped-ordinary-witness", candidate.commands[1].name);
        const expanded = (try candidate.expand(t.allocator, "/skill:untyped-ordinary-witness", "fixture", "fixture")) orelse
            return error.TestUnexpectedResult;
        defer t.allocator.free(expanded);
        try t.expect(std.mem.indexOf(u8, expanded, "Fictional body for untyped-ordinary-witness") != null);
        try t.expectEqual(@as(usize, 0), TypedProbe.personal_stats);
        try t.expectEqual(@as(usize, 0), TypedProbe.project_stats);
        try t.expectEqual(@as(usize, 1), TypedProbe.untyped_stats);
        try t.expectEqual(@as(usize, 0), TypedProbe.palette_stats);
        try t.expectEqualDeep([3]usize{ 0, 0, 1 }, TypedProbe.prompt_stats);
        const expanded_prompt = (try candidate.expand(t.allocator, "/untyped-ordinary-witness observed", "fixture", "fixture")) orelse
            return error.TestUnexpectedResult;
        defer t.allocator.free(expanded_prompt);
        try t.expectEqualStrings("Fictional registered prompt observed", expanded_prompt);
    }
}

test "profile literal registry identity narrows an already registered sibling package" {
    const t = std.testing;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var fixed: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = fixed[0..try tmp.dir.realPath(plain, &fixed)];
    const profile = try std.fs.path.join(a, &.{ root, "profile" });
    const cwd = try std.fs.path.join(a, &.{ root, "project" });
    const shared = try std.fs.path.join(a, &.{ root, "shared-pkg" });
    const unknown = try std.fs.path.join(a, &.{ root, "unregistered-pkg" });
    const label = try std.fmt.allocPrint(a, "path:{s}", .{shared});

    const Fixture = struct {
        const Entry = struct {
            source: []const u8,
            prompts: []const []const u8 = &.{"prompts/admitted.md"},
            skills: []const []const u8 = &.{},
        };

        fn settings(arena: Allocator, source: []const u8) ![]u8 {
            return std.json.Stringify.valueAlloc(arena, .{ .packages = [_]Entry{.{ .source = source }} }, .{});
        }
    };
    const Probe = struct {
        threadlocal var deny_manifest = false;
        threadlocal var denied: usize = 0;

        fn refused(path: []const u8) bool {
            const leaf = std.fs.path.basename(path);
            const blocked = eq(leaf, "withheld.md") or eq(leaf, "unregistered-pkg") or
                (deny_manifest and eq(leaf, "package.json"));
            if (blocked) denied += 1;
            return blocked;
        }
        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (refused(path)) return error.AccessDenied;
            return std.testing.io.vtable.dirStatFile(userdata, dir, path, opts);
        }
        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (refused(path)) return error.AccessDenied;
            return std.testing.io.vtable.dirOpenFile(userdata, dir, path, opts);
        }
        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (refused(path)) return error.AccessDenied;
            return std.testing.io.vtable.dirOpenDir(userdata, dir, path, opts);
        }
    };

    for ([_][]const u8{ "profile", "project/.pi", "shared-pkg/prompts", "unregistered-pkg/prompts" }) |leaf|
        try tmp.dir.createDirPath(plain, leaf);
    const package = packages.Package{ .name = "fictional-shared", .path = shared };
    try tmp.dir.writeFile(plain, .{
        .sub_path = "profile/packages.json",
        .data = try std.json.Stringify.valueAlloc(a, [_]packages.Package{package}, .{ .emit_null_optional_fields = false }),
    });
    try tmp.dir.writeFile(plain, .{
        .sub_path = "shared-pkg/package.json",
        .data = "{\"name\":\"fictional-shared\",\"pi\":{\"prompts\":[\"prompts/admitted.md\",\"prompts/withheld.md\"]}}",
    });
    try tmp.dir.writeFile(plain, .{ .sub_path = "shared-pkg/prompts/admitted.md", .data = "fictional owned body" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "shared-pkg/prompts/withheld.md", .data = "\xff" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "unregistered-pkg/package.json", .data = "must never be inspected" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "profile/settings.json", .data = try Fixture.settings(a, label) });

    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.open;
    table.dirOpenDir = Probe.openDir;
    const guarded: Io = .{ .userdata = plain.userdata, .vtable = &table };
    Probe.deny_manifest = false;
    Probe.denied = 0;
    defer {
        Probe.deny_manifest = false;
        Probe.denied = 0;
    }
    const opts: Options = .{ .no_context_files = true };
    var selected = try Snapshot.load(t.allocator, guarded, cwd, profile, opts);
    defer selected.deinit();
    try t.expectEqual(@as(usize, 1), selected.commands.len);
    try t.expectEqualStrings("admitted", selected.commands[0].name);
    try t.expectEqualStrings("fictional-shared", selected.commands[0].sourceInfo.source);
    try t.expectEqualStrings("user", selected.commands[0].sourceInfo.scope);

    Probe.deny_manifest = true;
    const different_case = try std.fs.path.join(a, &.{ root, "SHARED-PKG" });
    for ([_][]const u8{ unknown, different_case }) |identity| {
        const mismatch = try std.fmt.allocPrint(a, "path:{s}", .{identity});
        try tmp.dir.writeFile(plain, .{ .sub_path = "profile/settings.json", .data = try Fixture.settings(a, mismatch) });
        var withheld = try Snapshot.load(t.allocator, guarded, cwd, profile, opts);
        defer withheld.deinit();
        try t.expectEqual(@as(usize, 0), withheld.commands.len);
    }
    if (@import("builtin").os.tag == .windows) {
        const alias = try a.dupe(u8, shared);
        for (alias) |*ch| {
            if (ch.* == '\\' or ch.* == '/') ch.* = if (ch.* == '\\') '/' else '\\';
        }
        const mismatch = try std.fmt.allocPrint(a, "path:{s}", .{alias});
        try tmp.dir.writeFile(plain, .{ .sub_path = "profile/settings.json", .data = try Fixture.settings(a, mismatch) });
        var withheld = try Snapshot.load(t.allocator, guarded, cwd, profile, opts);
        defer withheld.deinit();
        try t.expectEqual(@as(usize, 0), withheld.commands.len);
    }

    var tombstone = package;
    tombstone.skills_enabled = false;
    tombstone.prompts_enabled = false;
    try tmp.dir.writeFile(plain, .{
        .sub_path = "project/.pi/packages.json",
        .data = try std.json.Stringify.valueAlloc(a, [_]packages.Package{tombstone}, .{ .emit_null_optional_fields = false }),
    });
    try tmp.dir.writeFile(plain, .{ .sub_path = "profile/settings.json", .data = try Fixture.settings(a, label) });
    var trusted = try Snapshot.load(t.allocator, guarded, cwd, profile, .{ .trusted = true, .no_context_files = true });
    defer trusted.deinit();
    try t.expectEqual(@as(usize, 0), trusted.commands.len);
    try t.expectEqual(@as(usize, 0), Probe.denied);

    const Bare = struct { source: []const u8 };
    const no_members = try std.json.Stringify.valueAlloc(a, .{ .packages = [_]Bare{.{ .source = label }} }, .{});
    const legacy_string = try std.json.Stringify.valueAlloc(a, .{ .packages = [_][]const u8{label} }, .{});
    for ([_][]const u8{ no_members, legacy_string }) |config_bytes|
        try t.expectError(error.UnsupportedPackageSelectionSource, package_selection.parse(a, config_bytes, profile));
    for ([_][]const u8{ "path:../shared-pkg", "path://fictional.invalid/pkgs", "path:\\\\?\\C:\\side", "path:/./shared-pkg", "path:C:shared" }) |bad|
        try t.expectError(error.UnsupportedPackageSelectionSource, package_selection.parse(a, try Fixture.settings(a, bad), profile));

    const nested = try std.fs.path.join(a, &.{ profile, "local-fixture" });
    const nested_label = try std.fmt.allocPrint(a, "path:{s}", .{nested});
    const entries = [_]Fixture.Entry{ .{ .source = "./local-fixture" }, .{ .source = nested_label } };
    const conflict = try std.json.Stringify.valueAlloc(a, .{ .packages = entries }, .{});
    try t.expectError(error.DuplicateFilteredPackageSelection, package_selection.parse(a, conflict, profile));
}

test "empty conventional SYSTEM keeps the default without retrying a lower override" {
    const t = std.testing;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for ([_][]const u8{ "work", "fallback" }) |dir| {
        try tmp.dir.createDirPath(plain, try std.fmt.allocPrint(a, "{s}/.pi", .{dir}));
        for ([_]struct { leaf: []const u8, data: []const u8 }{
            .{ .leaf = "AGENTS.md", .data = "Owned project context" },
            .{ .leaf = "APPEND_SYSTEM.md", .data = "CWD addendum" },
            .{ .leaf = ".pi/APPEND_SYSTEM.md", .data = "Project addendum" },
        }) |file| try tmp.dir.writeFile(plain, .{
            .sub_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, file.leaf }),
            .data = file.data,
        });
    }
    try tmp.dir.createDirPath(plain, "profile");
    try tmp.dir.writeFile(plain, .{ .sub_path = "profile/APPEND_SYSTEM.md", .data = "Profile addendum" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "profile/SYSTEM.md", .data = "\xff" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "work/SYSTEM.md", .data = "\xff" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "work/explicit-empty.md", .data = "" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "fallback/SYSTEM.md", .data = "Lower preamble" });

    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = try std.fs.path.resolve(a, &.{buf[0..try tmp.dir.realPath(plain, &buf)]});
    const work = try std.fs.path.join(a, &.{ root, "work" });
    const fallback = try std.fs.path.join(a, &.{ root, "fallback" });
    const profile = try std.fs.path.join(a, &.{ root, "profile" });
    const work_agents = try std.fs.path.join(a, &.{ work, "AGENTS.md" });
    const fallback_agents = try std.fs.path.join(a, &.{ fallback, "AGENTS.md" });
    const project_system = try std.fs.path.join(a, &.{ work, ".pi", "SYSTEM.md" });
    const allowed = [_][]const u8{
        work_agents,
        fallback_agents,
        project_system,
        try std.fs.path.resolve(a, &.{ work, "explicit-empty.md" }),
        try std.fs.path.join(a, &.{ fallback, ".pi", "SYSTEM.md" }),
        try std.fs.path.join(a, &.{ fallback, "SYSTEM.md" }),
        try std.fs.path.join(a, &.{ profile, "APPEND_SYSTEM.md" }),
        try std.fs.path.join(a, &.{ work, "APPEND_SYSTEM.md" }),
        try std.fs.path.join(a, &.{ work, ".pi", "APPEND_SYSTEM.md" }),
        try std.fs.path.join(a, &.{ fallback, "APPEND_SYSTEM.md" }),
        try std.fs.path.join(a, &.{ fallback, ".pi", "APPEND_SYSTEM.md" }),
    };
    const lower = [_][]const u8{
        try std.fs.path.join(a, &.{ work, "SYSTEM.md" }),
        try std.fs.path.join(a, &.{ profile, "SYSTEM.md" }),
    };
    const explicit_forbidden = [_][]const u8{ lower[0], lower[1], project_system };
    const Probe = struct {
        threadlocal var paths: []const []const u8 = &.{};
        threadlocal var forbidden: []const []const u8 = &.{};
        threadlocal var attempts: usize = 0;

        fn begin(available: []const []const u8, banned: []const []const u8) void {
            paths = available;
            forbidden = banned;
            attempts = 0;
        }

        fn denied(path: []const u8) bool {
            for (forbidden) |file| {
                if (!eq(path, file)) continue;
                attempts += 1;
                return true;
            }
            return false;
        }

        fn known(path: []const u8) bool {
            for (paths) |file| {
                if (eq(path, file)) return true;
            }
            return false;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (denied(path) or opts.follow_symlinks) return error.AccessDenied;
            // Report other ancestor files absent without delegating to the host.
            if (!known(path)) return error.FileNotFound;
            return t.io.vtable.dirStatFile(userdata, dir, path, opts);
        }

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (denied(path) or !known(path) or opts.mode != .read_only) return error.AccessDenied;
            return t.io.vtable.dirOpenFile(userdata, dir, path, opts);
        }
    };
    defer Probe.begin(&.{}, &.{});
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.open;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };

    const default_preamble = (system.AssembleOptions{}).base_prompt;
    try t.expect(default_preamble.len != 0);
    const addendum = "\n\nProfile addendum\n\nCWD addendum\n\nProject addendum";
    for ([_]struct {
        cwd: []const u8,
        project_body: ?[]const u8,
        explicit: ?[]const u8 = null,
        preamble: []const u8,
    }{
        .{ .cwd = work, .project_body = "", .preamble = default_preamble },
        .{ .cwd = work, .project_body = "\xef\xbb\xbf", .preamble = default_preamble },
        .{ .cwd = work, .project_body = "Project preamble", .preamble = "Project preamble" },
        .{ .cwd = work, .project_body = " \n", .preamble = " \n" },
        .{ .cwd = work, .project_body = "\xff", .explicit = "@explicit-empty.md", .preamble = "" },
        .{ .cwd = fallback, .project_body = null, .preamble = "Lower preamble" },
    }) |trial| {
        if (trial.project_body) |body| try tmp.dir.writeFile(plain, .{ .sub_path = "work/.pi/SYSTEM.md", .data = body });
        const banned: []const []const u8 = if (trial.explicit != null) &explicit_forbidden else &lower;
        Probe.begin(&allowed, banned);
        var snapshot = try Snapshot.load(t.allocator, io, trial.cwd, profile, .{
            .trusted = true,
            .no_skills = true,
            .no_prompt_templates = true,
            .system_prompt = trial.explicit,
        });
        defer snapshot.deinit();
        try t.expectEqual(@as(usize, 0), Probe.attempts);
        try t.expectEqualStrings(try std.mem.concat(a, u8, &.{ trial.preamble, addendum }), snapshot.base);
        const agents = if (eq(trial.cwd, work)) work_agents else fallback_agents;
        const expected_context = try std.fmt.allocPrint(a, "# Project context files\n\n## {s}\n\nOwned project context\n\n", .{agents});
        try t.expectEqual(@as(usize, 1), snapshot.context_count);
        try t.expectEqualStrings(expected_context, snapshot.context_prompt);
    }
}

test "registered package winner suppresses denied member opens and empty fallback before manifest" {
    const t = std.testing;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var absolute: [Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = absolute[0..try tmp.dir.realPath(plain, &absolute)];
    const profile = try std.fs.path.join(a, &.{ cwd, "profile" });
    const pkg_path = try std.fs.path.join(a, &.{ cwd, "shared" });

    const Probe = struct {
        const Phase = enum { member, manifest, untrusted_registry };
        threadlocal var phase: Phase = .member;
        threadlocal var trips: usize = 0;
        threadlocal var local_registry: []const u8 = "";

        fn refused(path: []const u8) bool {
            const leaf = std.fs.path.basename(path);
            const forbidden = switch (phase) {
                .member => eq(leaf, "SKILL.md") or eq(leaf, "denied-prompt.md"),
                .manifest => eq(leaf, "package.json"),
                .untrusted_registry => eq(path, local_registry),
            };
            if (forbidden) trips += 1;
            return forbidden;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (refused(path)) return error.AccessDenied;
            return std.testing.io.vtable.dirStatFile(userdata, dir, path, opts);
        }

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (refused(path)) return error.AccessDenied;
            return std.testing.io.vtable.dirOpenFile(userdata, dir, path, opts);
        }
    };

    try tmp.dir.createDirPath(plain, "profile");
    try tmp.dir.createDirPath(plain, ".pi");
    try tmp.dir.createDirPath(plain, "shared/skills/blocked/examples");
    try tmp.dir.createDirPath(plain, "shared/prompts");
    try tmp.dir.writeFile(plain, .{ .sub_path = "shared/package.json", .data = "{\"name\":\"fixture\",\"pi\":{\"skills\":[\"./skills\"],\"prompts\":[\"./prompts\"]}}" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "shared/skills/keep-skill.md", .data = "---\ndescription: owned flat skill\n---\nallowed" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "shared/skills/blocked/SKILL.md", .data = "\xff" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "shared/skills/blocked/examples/SKILL.md", .data = "---\nname: hidden-example\n---\nnot a separate admitted skill" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "shared/prompts/keep-prompt.md", .data = "owned allowed prompt" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "shared/prompts/denied-prompt.md", .data = "\xff" });
    const personal = packages.Package{ .name = "fixture", .path = pkg_path };
    var local = personal;
    local.excluded_skills = &.{"skills/blocked/SKILL.md"};
    local.excluded_prompts = &.{"prompts/denied-prompt.md"};
    try tmp.dir.writeFile(plain, .{ .sub_path = "profile/packages.json", .data = try std.json.Stringify.valueAlloc(a, [_]packages.Package{personal}, .{ .emit_null_optional_fields = false }) });
    try tmp.dir.writeFile(plain, .{ .sub_path = ".pi/packages.json", .data = try std.json.Stringify.valueAlloc(a, [_]packages.Package{local}, .{ .emit_null_optional_fields = false }) });

    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.open;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    Probe.phase = .member;
    Probe.trips = 0;
    defer {
        Probe.phase = .member;
        Probe.trips = 0;
        Probe.local_registry = "";
    }
    const trusted = Options{ .trusted = true, .no_context_files = true };
    var kept = try Snapshot.load(t.allocator, io, cwd, profile, trusted);
    defer kept.deinit();
    try t.expectEqual(@as(usize, 0), Probe.trips);
    try t.expectEqual(@as(usize, 2), kept.commands.len);
    try t.expectEqualStrings("skill:keep-skill", kept.commands[0].name);
    try t.expectEqualStrings("keep-prompt", kept.commands[1].name);
    for (kept.commands) |entry| try t.expectEqualStrings("project", entry.sourceInfo.scope);

    local.skills_enabled = false;
    local.prompts_enabled = false;
    try tmp.dir.writeFile(plain, .{ .sub_path = ".pi/packages.json", .data = try std.json.Stringify.valueAlloc(a, [_]packages.Package{local}, .{ .emit_null_optional_fields = false }) });
    Probe.phase = .manifest;
    var empty = try Snapshot.load(t.allocator, io, cwd, profile, trusted);
    defer empty.deinit();
    try t.expectEqual(@as(usize, 0), Probe.trips);
    try t.expectEqual(@as(usize, 0), empty.commands.len);

    try tmp.dir.writeFile(plain, .{ .sub_path = "shared/skills/blocked/SKILL.md", .data = "---\nname: now-personal\n---\nowned personal skill" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "shared/prompts/denied-prompt.md", .data = "owned personal prompt" });
    try tmp.dir.writeFile(plain, .{ .sub_path = ".pi/packages.json", .data = "untrusted fixture must not be read" });
    Probe.local_registry = try std.fs.path.join(a, &.{ cwd, ".pi", "packages.json" });
    Probe.phase = .untrusted_registry;
    var regular = try Snapshot.load(t.allocator, io, cwd, profile, .{ .no_context_files = true });
    defer regular.deinit();
    try t.expectEqual(@as(usize, 0), Probe.trips);
    try t.expectEqual(@as(usize, 4), regular.commands.len);
    for (regular.commands) |entry| {
        try t.expectEqualStrings("user", entry.sourceInfo.scope);
        try t.expect(!eq("skill:hidden-example", entry.name));
    }
}

test "explicit APPEND files retain empty positions without materializing empty literals" {
    const t = std.testing;
    const gpa = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "profile");
    try tmp.dir.writeFile(io, .{ .sub_path = "profile/APPEND_SYSTEM.md", .data = "Profile append" });
    try tmp.dir.writeFile(io, .{ .sub_path = "empty.md", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bom.md", .data = "\xef\xbb\xbf" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.md", .data = "\xff" });

    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = buf[0..try tmp.dir.realPath(io, &buf)];
    const profile = try std.fs.path.join(gpa, &.{ cwd, "profile" });
    defer gpa.free(profile);
    const preamble = "Fictional baseline";
    const with_profile = preamble ++ "\n\nProfile append";
    const opts: Options = .{
        .no_context_files = true,
        .no_skills = true,
        .no_prompt_templates = true,
        .system_prompt = preamble,
    };

    for ([_]struct {
        args: []const []const u8,
        expected: []const u8,
        disable_conventional: bool = false,
    }{
        .{ .args = &.{ "First", "@empty.md", "Last" }, .expected = with_profile ++ "\n\nFirst\n\n\n\nLast" },
        .{ .args = &.{ "First", "@bom.md", "Last" }, .expected = with_profile ++ "\n\nFirst\n\n\n\nLast" },
        .{ .args = &.{ "First", "", "@@empty.md", "Last" }, .expected = with_profile ++ "\n\nFirst\n\n@empty.md\n\nLast" },
        .{ .args = &.{ "", "@empty.md", "" }, .expected = with_profile },
        .{ .args = &.{ "@empty.md", "Middle", "@bom.md" }, .expected = with_profile ++ "\n\n\n\nMiddle\n\n" },
        .{ .args = &.{ "@empty.md", "@bom.md" }, .expected = with_profile ++ "\n\n\n\n" },
        .{ .args = &.{ "First", "@empty.md", "Last" }, .expected = preamble ++ "\n\nFirst\n\n\n\nLast", .disable_conventional = true },
    }) |example| {
        var current = opts;
        current.append_system = example.args;
        current.no_default_append_system_prompt = example.disable_conventional;
        var snapshot = try Snapshot.load(gpa, io, cwd, profile, current);
        defer snapshot.deinit();
        try t.expectEqualStrings(example.expected, snapshot.base);
    }

    var invalid = opts;
    for ([_]struct { input: []const u8, expected: anyerror }{
        .{ .input = "@", .expected = error.ExpectedPromptFile },
        .{ .input = "@missing.md", .expected = error.FileNotFound },
        .{ .input = "@bad.md", .expected = error.InvalidContextEncoding },
    }) |example| {
        const args = [_][]const u8{example.input};
        invalid.append_system = &args;
        try t.expectError(example.expected, Snapshot.load(gpa, io, cwd, profile, invalid));
    }
    const too_many = [_][]const u8{""} ** 129;
    invalid.append_system = &too_many;
    try t.expectError(error.TooManyPromptInputs, Snapshot.load(gpa, io, cwd, profile, invalid));
    const over_budget = try gpa.alloc(u8, 4 * 1024 * 1024);
    defer gpa.free(over_budget);
    @memset(over_budget, 'x');
    const args = [_][]const u8{ "@empty.md", over_budget };
    invalid.append_system = &args;
    try t.expectError(error.SystemPromptTooLarge, Snapshot.load(gpa, io, cwd, profile, invalid));
}

test "typed registered Markdown probes and opens each exact declared member once" {
    const t = std.testing;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Fixture = struct {
        fn write(dir: Io.Dir, sub_path: []const u8, bytes: []const u8) !void {
            try dir.createDirPath(t.io, std.fs.path.dirname(sub_path) orelse return error.TestUnexpectedResult);
            try dir.writeFile(t.io, .{ .sub_path = sub_path, .data = bytes });
        }

        fn expectWinner(alloc: Allocator, snapshot: *const Snapshot, scope: []const u8, count: usize) !void {
            try t.expectEqual(count, snapshot.commands.len);
            try t.expectEqual(@as(usize, 1), snapshot.found.len);
            try t.expectEqualStrings("skill:repeat-skill", snapshot.commands[0].name);
            try t.expectEqualStrings("review", snapshot.commands[1].name);
            try t.expectEqualStrings(scope, snapshot.commands[1].sourceInfo.scope);
            try t.expectEqualStrings("package", snapshot.commands[1].sourceInfo.origin);
            try t.expectEqualStrings("First admitted review", snapshot.commands[1].description);
            const body = (try snapshot.expand(alloc, "/review", "offline", "fixture")) orelse return error.TestUnexpectedResult;
            try t.expectEqualStrings("first admitted fictional body", body);
        }
    };

    const Probe = struct {
        const Member = enum { first, later, skill, denied, unlisted, unbound };
        const Counts = [6]usize;
        threadlocal var first_dir: []const u8 = "";
        threadlocal var later_dir: []const u8 = "";
        threadlocal var legacy = false;
        threadlocal var stats: Counts = .{ 0, 0, 0, 0, 0, 0 };
        threadlocal var opens: Counts = .{ 0, 0, 0, 0, 0, 0 };

        fn member(dir: Io.Dir, path: []const u8) ?Member {
            const leaf = std.fs.path.basename(path);
            if (eq(leaf, "repeat-skill.md")) return .skill;
            if (eq(leaf, "typed-denied.md")) return .denied;
            if (eq(leaf, "typed-unlisted.md")) return .unlisted;
            if (!eq(leaf, "review.md")) return null;
            var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
            const directory = from_path: {
                if (std.fs.path.isAbsolute(path)) {
                    const parent = std.fs.path.dirname(path) orelse return .unbound;
                    break :from_path parent;
                }
                if (dir.handle == Io.Dir.cwd().handle or !eq(path, leaf)) return .unbound;
                const used = dir.realPath(t.io, &buffer) catch return .unbound;
                break :from_path buffer[0..used];
            };
            if (eq(directory, first_dir)) return .first;
            if (eq(directory, later_dir)) return .later;
            return .unbound;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (member(dir, path)) |which| {
                stats[@intFromEnum(which)] += 1;
                if (opts.follow_symlinks or which == .unbound or (!legacy and (which == .denied or which == .unlisted)))
                    return error.AccessDenied;
            }
            return t.io.vtable.dirStatFile(userdata, dir, path, opts);
        }

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (member(dir, path)) |which| {
                opens[@intFromEnum(which)] += 1;
                if (which == .denied or which == .unbound or (!legacy and which == .unlisted)) return error.AccessDenied;
            }
            return t.io.vtable.dirOpenFile(userdata, dir, path, opts);
        }

        fn begin(keep_legacy: bool) void {
            legacy = keep_legacy;
            stats = .{ 0, 0, 0, 0, 0, 0 };
            opens = .{ 0, 0, 0, 0, 0, 0 };
        }

        fn expect(want_stats: Counts, want_opens: Counts) !void {
            try t.expectEqualSlices(usize, &want_stats, &stats);
            try t.expectEqualSlices(usize, &want_opens, &opens);
        }
    };

    try tmp.dir.createDirPath(plain, "work/.pi");
    try tmp.dir.createDirPath(plain, "profile");
    try Fixture.write(tmp.dir, "shared/first/review.md", "---\ndescription: First admitted review\n---\nfirst admitted fictional body");
    try Fixture.write(tmp.dir, "shared/later/review.md", "---\ndescription: Later admitted review\n---\nlater fictional body");
    try Fixture.write(tmp.dir, "shared/skills/repeat-skill.md", "---\ndescription: admitted repeated skill\n---\nown fictional skill");
    try Fixture.write(tmp.dir, "shared/other/typed-denied.md", "Must not be opened.");
    try Fixture.write(tmp.dir, "shared/other/typed-unlisted.md", "Legacy-only fictional prompt.");
    const manifest = "shared/package.json";
    try Fixture.write(
        tmp.dir,
        manifest,
        "{\"name\":\"repeat-fixture\",\"pi\":{\"skills\":[\"skills/repeat-skill.md\",\"./skills/repeat-skill.md\"]," ++
            "\"prompts\":[\"first/review.md\",\"first/review.md\",\"./first/review.md\",\"later/review.md\"," ++
            "\"other/typed-denied.md\",\"./other/typed-denied.md\",\"other/typed-unlisted.md\"]}}",
    );
    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const pkg_root = try tmp.dir.realPathFileAlloc(plain, "shared", a);
    const identity = try std.fmt.allocPrint(a, "path:{s}", .{pkg_root});
    const registration: packages.Package = .{
        .name = "repeat-fixture",
        .path = pkg_root,
        .excluded_prompts = &.{"other/typed-denied.md"},
    };
    const registry = try std.json.Stringify.valueAlloc(a, [_]packages.Package{registration}, .{ .emit_null_optional_fields = false });
    try Fixture.write(tmp.dir, "work/.pi/packages.json", registry);
    try Fixture.write(tmp.dir, "profile/packages.json", registry);
    const Typed = struct { source: []const u8, skills: []const []const u8, prompts: []const []const u8 };
    const policy = try std.json.Stringify.valueAlloc(a, .{
        .packages = [_]Typed{.{
            .source = identity,
            .skills = &.{"skills/repeat-skill.md"},
            .prompts = &.{ "first/review.md", "later/review.md", "other/typed-denied.md" },
        }},
    }, .{});
    try Fixture.write(tmp.dir, "work/.pi/settings.json", policy);
    try Fixture.write(tmp.dir, "profile/settings.json", policy);

    Probe.first_dir = try tmp.dir.realPathFileAlloc(plain, "shared/first", a);
    Probe.later_dir = try tmp.dir.realPathFileAlloc(plain, "shared/later", a);
    defer {
        Probe.first_dir = "";
        Probe.later_dir = "";
        Probe.begin(false);
    }
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.open;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    var opts: Options = .{
        .no_context_files = true,
        .no_default_append_system_prompt = true,
        .system_prompt = "one fixed fictional system",
    };

    for ([_]bool{ false, true }) |trusted| {
        opts.trusted = trusted;
        opts.project_package_member_filters = trusted;
        Probe.begin(false);
        var snapshot = try Snapshot.load(t.allocator, io, cwd, profile, opts);
        defer snapshot.deinit();
        // The held project reader still performs both of its existing
        // identity checks, but each selected member is opened only once.
        try Probe.expect(if (trusted) .{ 2, 2, 2, 0, 0, 0 } else .{ 1, 1, 1, 0, 0, 0 }, .{ 1, 1, 1, 0, 0, 0 });
        try Fixture.expectWinner(a, &snapshot, if (trusted) "project" else "user", 2);
    }

    // The legacy null member policy still encounters raw manifest repeats
    // and can admit the other declaration. Its stored denial still wins.
    try Fixture.write(tmp.dir, "profile/settings.json", "{}");
    opts.trusted = false;
    opts.project_package_member_filters = false;
    Probe.begin(true);
    var legacy = try Snapshot.load(t.allocator, io, cwd, profile, opts);
    defer legacy.deinit();
    try Probe.expect(.{ 3, 1, 2, 2, 1, 0 }, .{ 3, 1, 2, 0, 1, 0 });
    try Fixture.expectWinner(a, &legacy, "user", 3);
    const legacy_body = (try legacy.expand(a, "/typed-unlisted", "offline", "fixture")) orelse return error.TestUnexpectedResult;
    try t.expectEqualStrings("Legacy-only fictional prompt.", legacy_body);

    // A later malformed declaration still refuses the entire held plan,
    // even after valid repeated requests were matched.
    try Fixture.write(
        tmp.dir,
        manifest,
        "{\"name\":\"repeat-fixture\",\"pi\":{\"prompts\":[\"first/review.md\",\"./first/review.md\",\"../malformed.md\"]}}",
    );
    opts.trusted = true;
    opts.project_package_member_filters = true;
    Probe.begin(false);
    try t.expectError(error.UnsafeResourcePath, Snapshot.load(t.allocator, io, cwd, profile, opts));
    try Probe.expect(.{ 0, 0, 0, 0, 0, 0 }, .{ 0, 0, 0, 0, 0, 0 });
}

test "held force restoration preserves manifest first winner and final exclusion prevents earlier probes" {
    const t = std.testing;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const root = "work/.pi/collision-bundle";
    const first_prompt = "winner-first/review.md";
    const later_prompt = "winner-later/review.md";
    const first_skill = "winner-first/shared-skill.md";
    const later_skill = "winner-later/shared-skill.md";
    const Fixture = struct {
        fn write(dir: Io.Dir, sub_path: []const u8, bytes: []const u8) !void {
            try dir.createDirPath(t.io, std.fs.path.dirname(sub_path) orelse return error.TestUnexpectedResult);
            try dir.writeFile(t.io, .{ .sub_path = sub_path, .data = bytes });
        }

        fn policy(alloc: Allocator, dir: Io.Dir, skills_list: []const []const u8, prompts_list: []const []const u8) !void {
            const raw = try std.json.Stringify.valueAlloc(alloc, .{
                .packages = [_]struct { source: []const u8, skills: []const []const u8, prompts: []const []const u8 }{.{
                    .source = "./collision-bundle",
                    .skills = skills_list,
                    .prompts = prompts_list,
                }},
            }, .{});
            try write(dir, "work/.pi/settings.json", raw);
        }

        fn expectWinner(alloc: Allocator, snapshot: *const Snapshot, parent: []const u8, prompt_description: []const u8, prompt_body: []const u8, skill_body: []const u8) !void {
            try t.expectEqual(@as(usize, 2), snapshot.commands.len);
            try t.expectEqual(@as(usize, 1), snapshot.found.len);
            for (snapshot.commands) |command| {
                try t.expectEqualStrings("project", command.sourceInfo.scope);
                try t.expectEqualStrings("package", command.sourceInfo.origin);
                try t.expectEqualStrings(parent, std.fs.path.dirname(command.sourceInfo.path) orelse return error.TestUnexpectedResult);
                if (eq(command.name, "review")) try t.expectEqualStrings(prompt_description, command.description);
            }
            const prompt = (try snapshot.expand(alloc, "/review", "offline", "fixture")) orelse return error.TestUnexpectedResult;
            try t.expectEqualStrings(prompt_body, prompt);
            const skill = (try snapshot.expand(alloc, "/skill:shared-review", "offline", "fixture")) orelse return error.TestUnexpectedResult;
            try t.expect(std.mem.indexOf(u8, skill, skill_body) != null);
        }
    };

    const Probe = struct {
        const Side = enum { first, later, unbound };
        threadlocal var first_dir: []const u8 = "";
        threadlocal var later_dir: []const u8 = "";
        threadlocal var deny_first = false;
        threadlocal var stats: [3]usize = .{ 0, 0, 0 };
        threadlocal var opens: [3]usize = .{ 0, 0, 0 };

        fn begin(deny: bool) void {
            deny_first = deny;
            stats = .{ 0, 0, 0 };
            opens = .{ 0, 0, 0 };
        }

        fn classify(dir: Io.Dir, path: []const u8) ?Side {
            const leaf = std.fs.path.basename(path);
            if (eq(leaf, "winner-first")) return .first;
            if (eq(leaf, "winner-later")) return .later;
            if (!eq(leaf, "review.md") and !eq(leaf, "shared-skill.md")) return null;
            var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
            const directory = from_path: {
                if (std.fs.path.isAbsolute(path)) break :from_path std.fs.path.dirname(path) orelse return .unbound;
                if (dir.handle == Io.Dir.cwd().handle or !eq(leaf, path)) return .unbound;
                const used = dir.realPath(t.io, &buffer) catch return .unbound;
                break :from_path buffer[0..used];
            };
            if (eq(directory, first_dir)) return .first;
            if (eq(directory, later_dir)) return .later;
            return .unbound;
        }

        fn refused(which: Side) bool {
            return which == .unbound or (which == .first and deny_first);
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (classify(dir, path)) |which| {
                stats[@intFromEnum(which)] += 1;
                if (refused(which)) return error.AccessDenied;
            }
            return t.io.vtable.dirStatFile(userdata, dir, path, opts);
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (classify(dir, path)) |which| {
                opens[@intFromEnum(which)] += 1;
                if (refused(which)) return error.AccessDenied;
            }
            return t.io.vtable.dirOpenDir(userdata, dir, path, opts);
        }

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (classify(dir, path)) |which| {
                opens[@intFromEnum(which)] += 1;
                if (refused(which)) return error.AccessDenied;
            }
            var file = try t.io.vtable.dirOpenFile(userdata, dir, path, opts);
            // Counted native no-follow opens retain their actual mode even
            // though this test decorator changes the open vtable identity.
            const target = @import("builtin");
            if (comptime target.os.tag == .windows and std.mem.eql(u8, target.zig_version_string, "0.16.0")) {
                const native = Io.Threaded.global_single_threaded.io().vtable;
                const leaf = std.fs.path.basename(path);
                if ((eq(leaf, "package.json") or eq(leaf, "review.md") or eq(leaf, "shared-skill.md")) and
                    opts.mode == .read_only and !opts.allow_directory and !opts.follow_symlinks and
                    t.io.vtable.dirOpenFile == native.dirOpenFile and t.io.vtable.fileReadPositional == native.fileReadPositional)
                    file.flags.nonblocking = true;
            }
            return file;
        }
    };

    const manifest = root ++ "/package.json";
    try Fixture.write(tmp.dir, manifest, "{\"name\":\"collision-fixture\",\"pi\":{\"skills\":[\"" ++ first_skill ++ "\",\"" ++ later_skill ++ "\"],\"prompts\":[\"" ++ first_prompt ++ "\",\"" ++ later_prompt ++ "\"]}}");
    try Fixture.write(tmp.dir, root ++ "/" ++ first_prompt, "---\ndescription: First manifest prompt\n---\nfirst fictional review");
    try Fixture.write(tmp.dir, root ++ "/" ++ later_prompt, "---\ndescription: Later manifest prompt\n---\nlater fictional review");
    try Fixture.write(tmp.dir, root ++ "/" ++ first_skill, "---\nname: shared-review\n---\nfirst fictional skill");
    try Fixture.write(tmp.dir, root ++ "/" ++ later_skill, "---\nname: shared-review\n---\nlater fictional skill");
    try tmp.dir.createDirPath(plain, "profile");
    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const pkg_root = try tmp.dir.realPathFileAlloc(plain, root, a);
    const registration: packages.Package = .{ .name = "collision-fixture", .path = pkg_root };
    const registry = try std.json.Stringify.valueAlloc(a, [_]packages.Package{registration}, .{ .emit_null_optional_fields = false });
    try Fixture.write(tmp.dir, "work/.pi/packages.json", registry);

    Probe.first_dir = try tmp.dir.realPathFileAlloc(plain, root ++ "/winner-first", a);
    Probe.later_dir = try tmp.dir.realPathFileAlloc(plain, root ++ "/winner-later", a);
    defer {
        Probe.first_dir = "";
        Probe.later_dir = "";
        Probe.begin(false);
    }
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenDir = Probe.openDir;
    table.dirOpenFile = Probe.open;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    const opts: Options = .{
        .trusted = true,
        .project_package_member_filters = true,
        .no_context_files = true,
        .no_default_append_system_prompt = true,
        .system_prompt = "fictional first-winner collision",
    };

    // The policy's restored earlier positive is appended after the
    // unaffected later member. Manifest traversal still determines the
    // first same-name skill and prompt, not that selection array order.
    for ([_]struct { skills_list: []const []const u8, prompts_list: []const []const u8 }{
        .{ .skills_list = &.{ first_skill, later_skill, "!" ++ first_skill, "+" ++ first_skill }, .prompts_list = &.{ first_prompt, later_prompt, "!" ++ first_prompt, "+" ++ first_prompt } },
        .{ .skills_list = &.{ "+" ++ first_skill, first_skill, "!" ++ first_skill, later_skill }, .prompts_list = &.{ "+" ++ first_prompt, first_prompt, "!" ++ first_prompt, later_prompt } },
        .{ .skills_list = &.{ first_skill, later_skill, "!winner-first/*.md", "+" ++ first_skill }, .prompts_list = &.{ first_prompt, later_prompt, "!winner-first/*.md", "+" ++ first_prompt } },
        .{ .skills_list = &.{ "+" ++ first_skill, "!winner-first/*.md", first_skill, later_skill }, .prompts_list = &.{ "+" ++ first_prompt, "!winner-first/*.md", first_prompt, later_prompt } },
    }) |setting| {
        try Fixture.policy(a, tmp.dir, setting.skills_list, setting.prompts_list);
        Probe.begin(false);
        var restored = try Snapshot.load(t.allocator, io, cwd, profile, opts);
        defer restored.deinit();
        try Fixture.expectWinner(a, &restored, Probe.first_dir, "First manifest prompt", "first fictional review", "first fictional skill");
        try t.expect(Probe.stats[0] > 0 and Probe.stats[1] > 0 and Probe.opens[0] > 0 and Probe.opens[1] > 0);
        try t.expectEqual(@as(usize, 0), Probe.stats[2] + Probe.opens[2]);
    }

    // Reverse the manifest itself without changing the valid restoration.
    // The later-named directory now really is first in the declaration.
    try Fixture.write(tmp.dir, manifest, "{\"name\":\"collision-fixture\",\"pi\":{\"skills\":[\"" ++ later_skill ++ "\",\"" ++ first_skill ++ "\"],\"prompts\":[\"" ++ later_prompt ++ "\",\"" ++ first_prompt ++ "\"]}}");
    Probe.begin(false);
    {
        var reordered = try Snapshot.load(t.allocator, io, cwd, profile, opts);
        defer reordered.deinit();
        try Fixture.expectWinner(a, &reordered, Probe.later_dir, "Later manifest prompt", "later fictional review", "later fictional skill");
        try t.expectEqual(@as(usize, 0), Probe.stats[2] + Probe.opens[2]);
    }
    try Fixture.write(tmp.dir, manifest, "{\"name\":\"collision-fixture\",\"pi\":{\"skills\":[\"" ++ first_skill ++ "\",\"" ++ later_skill ++ "\"],\"prompts\":[\"" ++ first_prompt ++ "\",\"" ++ later_prompt ++ "\"]}}");

    // Use a separate valid force-exclusion list: no mixed-negative
    // contradiction is introduced. '+' cannot override final '-', so the
    // competing earlier declarations cannot even cause a member/parent probe.
    for ([_]struct { skills_list: []const []const u8, prompts_list: []const []const u8 }{
        .{ .skills_list = &.{ first_skill, later_skill, "+" ++ first_skill, "-" ++ first_skill }, .prompts_list = &.{ first_prompt, later_prompt, "+" ++ first_prompt, "-" ++ first_prompt } },
        .{ .skills_list = &.{ "-" ++ first_skill, "+" ++ first_skill, first_skill, later_skill }, .prompts_list = &.{ "-" ++ first_prompt, "+" ++ first_prompt, first_prompt, later_prompt } },
        .{ .skills_list = &.{ first_skill, later_skill, "!winner-first/*.md", "+" ++ first_skill, "-" ++ first_skill }, .prompts_list = &.{ first_prompt, later_prompt, "!winner-first/*.md", "+" ++ first_prompt, "-" ++ first_prompt } },
        .{ .skills_list = &.{ "-" ++ first_skill, "+" ++ first_skill, "!winner-first/*.md", first_skill, later_skill }, .prompts_list = &.{ "-" ++ first_prompt, "+" ++ first_prompt, "!winner-first/*.md", first_prompt, later_prompt } },
    }) |setting| {
        try Fixture.policy(a, tmp.dir, setting.skills_list, setting.prompts_list);
        Probe.begin(true);
        var excluded = try Snapshot.load(t.allocator, io, cwd, profile, opts);
        defer excluded.deinit();
        try Fixture.expectWinner(a, &excluded, Probe.later_dir, "Later manifest prompt", "later fictional review", "later fictional skill");
        try t.expectEqual(@as(usize, 0), Probe.stats[0] + Probe.opens[0] + Probe.stats[2] + Probe.opens[2]);
        try t.expect(Probe.stats[1] > 0 and Probe.opens[1] > 0);
    }
    try t.expectEqualStrings(registry, try tmp.dir.readFileAlloc(plain, "work/.pi/packages.json", a, .limited(4096)));
}
test "trusted autoload-false package delta only subtracts retained typed personal Markdown before probes" {
    const t = std.testing;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Fixture = struct {
        fn write(dir: Io.Dir, path: []const u8, bytes: []const u8) !void {
            try dir.createDirPath(t.io, std.fs.path.dirname(path) orelse return error.TestUnexpectedResult);
            try dir.writeFile(t.io, .{ .sub_path = path, .data = bytes });
        }

        fn settings(alloc: Allocator, source: []const u8, removed_skills: ?[]const []const u8, removed_prompts: ?[]const []const u8) ![]const u8 {
            const Entry = struct {
                source: []const u8,
                autoload: bool = false,
                skills: ?[]const []const u8,
                prompts: ?[]const []const u8,
            };
            return std.json.Stringify.valueAlloc(alloc, .{ .packages = [_]Entry{.{
                .source = source,
                .skills = removed_skills,
                .prompts = removed_prompts,
            }} }, .{ .emit_null_optional_fields = false });
        }

        fn check(alloc: Allocator, snap: *const Snapshot, dropped: bool) !void {
            const keep = (try snap.expand(alloc, "/delta-keep", "offline", "fixture")) orelse return error.TestUnexpectedResult;
            try t.expectEqualStrings("kept fictional prompt", keep);
            const drop = try snap.expand(alloc, "/delta-drop", "offline", "fixture");
            if (dropped) {
                try t.expect(drop == null);
            } else {
                try t.expectEqualStrings("otherwise admitted prompt", drop orelse return error.TestUnexpectedResult);
            }
            try t.expect((try snap.expand(alloc, "/delta-registry-denied", "offline", "fixture")) == null);
            try t.expectEqual(@as(usize, if (dropped) 1 else 2), snap.found.len);
            try t.expectEqual(@as(usize, if (dropped) 2 else 4), snap.commands.len);
            for (snap.commands) |command| {
                try t.expectEqualStrings("user", command.sourceInfo.scope);
                try t.expectEqualStrings("package", command.sourceInfo.origin);
            }
        }
    };

    const Probe = struct {
        const Mark = enum { drop_skill, drop_prompt, stored_deny };
        threadlocal var deny = false;
        threadlocal var deny_packages = false;
        threadlocal var package_attempts: usize = 0;
        threadlocal var unselected_attempts: usize = 0;
        threadlocal var kept_attempts: usize = 0;
        threadlocal var deny_keep = false;

        fn blocked(path: []const u8) bool {
            const leaf = std.fs.path.basename(path);
            if (eq(leaf, "delta-keep.md") or eq(leaf, "delta-keep-skill.md")) {
                kept_attempts += 1;
                if (deny_keep) return true;
            }
            if (eq(leaf, "delta-unselected.md")) {
                unselected_attempts += 1;
                return true;
            }
            if (eq(leaf, "shared") or eq(leaf, "unregistered") or eq(leaf, "package.json") or
                std.mem.startsWith(u8, leaf, "delta-"))
            {
                package_attempts += 1;
                return deny_packages or eq(leaf, "unregistered");
            }
            return false;
        }
        threadlocal var stats: [3]usize = .{ 0, 0, 0 };
        threadlocal var opens: [3]usize = .{ 0, 0, 0 };

        fn member(path: []const u8) ?Mark {
            const leaf = std.fs.path.basename(path);
            if (eq(leaf, "delta-drop-skill.md") or eq(leaf, "delta-drop-extra-skill.md")) return .drop_skill;
            if (eq(leaf, "delta-drop.md") or eq(leaf, "delta-drop-extra.md")) return .drop_prompt;
            if (eq(leaf, "delta-registry-denied.md")) return .stored_deny;
            return null;
        }

        fn begin(block: bool) void {
            deny = block;
            deny_packages = false;
            package_attempts = 0;
            unselected_attempts = 0;
            kept_attempts = 0;
            deny_keep = false;
            stats = .{ 0, 0, 0 };
            opens = .{ 0, 0, 0 };
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (member(path)) |mark| {
                stats[@intFromEnum(mark)] += 1;
                if (deny or mark == .stored_deny or options.follow_symlinks) return error.AccessDenied;
            }
            if (blocked(path)) return error.AccessDenied;
            return t.io.vtable.dirStatFile(userdata, dir, path, options);
        }

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (member(path)) |mark| {
                opens[@intFromEnum(mark)] += 1;
                if (deny or mark == .stored_deny) return error.AccessDenied;
            }
            if (blocked(path)) return error.AccessDenied;
            return t.io.vtable.dirOpenFile(userdata, dir, path, options);
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (blocked(path)) return error.AccessDenied;
            return t.io.vtable.dirOpenDir(userdata, dir, path, options);
        }

        fn expectNone() !void {
            try t.expectEqual([3]usize{ 0, 0, 0 }, stats);
            try t.expectEqual([3]usize{ 0, 0, 0 }, opens);
            try t.expectEqual(@as(usize, 0), unselected_attempts);
        }
    };

    try tmp.dir.createDirPath(plain, "work/.pi");
    try tmp.dir.createDirPath(plain, "profile");
    try tmp.dir.createDirPath(plain, "unregistered");
    try Fixture.write(tmp.dir, "shared/skills/delta-keep-skill.md", "---\ndescription: kept skill\n---\nfictional");
    try Fixture.write(tmp.dir, "shared/skills/delta-drop-skill.md", "---\ndescription: dropped skill\n---\nfictional");
    try Fixture.write(tmp.dir, "shared/skills/delta-drop-extra-skill.md", "---\ndescription: extra dropped skill\n---\nfictional");
    try Fixture.write(tmp.dir, "shared/prompts/delta-keep.md", "kept fictional prompt");
    try Fixture.write(tmp.dir, "shared/prompts/delta-drop.md", "otherwise admitted prompt");
    try Fixture.write(tmp.dir, "shared/prompts/delta-drop-extra.md", "otherwise admitted extra prompt");
    try Fixture.write(tmp.dir, "shared/prompts/delta-registry-denied.md", "Owner-disabled fictional prompt.");
    try Fixture.write(tmp.dir, "shared/prompts/delta-unselected.md", "Never selected by the fictional personal profile.");
    const manifest =
        "{\"name\":\"delta-fixture\",\"pi\":{\"skills\":[\"skills/delta-keep-skill.md\",\"./skills/delta-drop-skill.md\",\"skills/delta-drop-extra-skill.md\"]," ++
        "\"prompts\":[\"prompts/delta-keep.md\",\"prompts/delta-drop.md\",\"prompts/delta-registry-denied.md\",\"prompts/delta-unselected.md\",\"prompts/delta-drop-extra.md\"]}}";
    try Fixture.write(tmp.dir, "shared/package.json", manifest);
    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const shared = try tmp.dir.realPathFileAlloc(plain, "shared", a);
    const unregistered = try tmp.dir.realPathFileAlloc(plain, "unregistered", a);
    const identity = try std.fmt.allocPrint(a, "path:{s}", .{shared});
    const unrelated_identity = try std.fmt.allocPrint(a, "path:{s}", .{unregistered});
    const row: packages.Package = .{
        .name = "delta-fixture",
        .path = shared,
        .excluded_prompts = &.{"prompts/delta-registry-denied.md"},
    };
    const registry = try std.json.Stringify.valueAlloc(a, [_]packages.Package{row}, .{});
    try Fixture.write(tmp.dir, "profile/packages.json", registry);
    const Typed = struct { source: []const u8, skills: []const []const u8, prompts: []const []const u8 };
    const profile_policy = try std.json.Stringify.valueAlloc(a, .{ .packages = [_]Typed{.{
        .source = identity,
        .skills = &.{ "skills/delta-keep-skill.md", "skills/delta-drop-skill.md" },
        .prompts = &.{ "prompts/delta-keep.md", "prompts/delta-drop.md", "prompts/delta-registry-denied.md" },
    }} }, .{});
    try Fixture.write(tmp.dir, "profile/settings.json", profile_policy);
    const project_settings = "work/.pi/settings.json";
    const delta = try Fixture.settings(a, identity, &.{"-skills/delta-drop-skill.md"}, &.{ "-prompts/delta-drop.md", "-prompts/delta-registry-denied.md" });
    try Fixture.write(tmp.dir, project_settings, delta);

    defer Probe.begin(false);
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.open;
    table.dirOpenDir = Probe.openDir;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    var opts: Options = .{
        .no_context_files = true,
        .no_default_append_system_prompt = true,
        .system_prompt = "fixed fictional system",
    };
    for ([_]bool{ false, true }) |trusted| {
        Probe.begin(false);
        opts.trusted = trusted;
        opts.project_package_member_filters = !trusted;
        var original = try Snapshot.load(t.allocator, io, cwd, profile, opts);
        defer original.deinit();
        try Fixture.check(a, &original, false);
        try t.expect(Probe.stats[0] != 0 and Probe.stats[1] != 0 and Probe.stats[2] == 0);
        try t.expectEqual([3]usize{ 1, 1, 0 }, Probe.opens);
    }

    opts.project_package_member_filters = true;
    // Keep the original path: witness and then exercise the byte-identical
    // raw absolute key from the same held trusted settings base.
    Probe.begin(true);
    {
        var prefixed = try Snapshot.load(t.allocator, io, cwd, profile, opts);
        defer prefixed.deinit();
        try Probe.expectNone();
        try Fixture.check(a, &prefixed, true);
    }
    const raw_delta = try Fixture.settings(a, shared, &.{"-skills/delta-drop-skill.md"}, &.{ "-prompts/delta-drop.md", "-prompts/delta-registry-denied.md" });
    try Fixture.write(tmp.dir, project_settings, raw_delta);
    for ([_]bool{ false, true }) |trusted| {
        Probe.begin(false);
        opts.trusted = trusted;
        opts.project_package_member_filters = !trusted;
        var inert = try Snapshot.load(t.allocator, io, cwd, profile, opts);
        defer inert.deinit();
        try Fixture.check(a, &inert, false);
        try t.expectEqual([3]usize{ 1, 1, 0 }, Probe.opens);
    }
    opts.project_package_member_filters = true;
    Probe.begin(true);
    var current = try Snapshot.load(t.allocator, io, cwd, profile, opts);
    defer current.deinit();
    try Probe.expectNone();
    try Fixture.check(a, &current, true);

    opts.no_skills = true;
    Probe.begin(true);
    {
        var prompts_only = try Snapshot.load(t.allocator, io, cwd, profile, opts);
        defer prompts_only.deinit();
        try t.expectEqual(@as(usize, 0), prompts_only.found.len);
        try t.expectEqual(@as(usize, 1), prompts_only.commands.len);
        try t.expectEqualStrings("delta-keep", prompts_only.commands[0].name);
        try Probe.expectNone();
    }
    opts.no_skills = false;

    // Bounded bang exclusions are active only on an exact retained typed
    // personal member under the same trusted held project opt-in.
    const bang_delta = try Fixture.settings(a, shared, &.{"!./skills/delta-drop-skill.md"}, &.{ "!prompts/delta-drop.md", "-prompts/delta-registry-denied.md" });
    try Fixture.write(tmp.dir, project_settings, bang_delta);
    for ([_]bool{ false, true }) |trusted| {
        Probe.begin(false);
        opts.trusted = trusted;
        opts.project_package_member_filters = !trusted;
        var inert = try Snapshot.load(t.allocator, io, cwd, profile, opts);
        defer inert.deinit();
        try Fixture.check(a, &inert, false);
        try t.expectEqual([3]usize{ 1, 1, 0 }, Probe.opens);
        try t.expectEqual(@as(usize, 0), Probe.unselected_attempts);
    }
    opts.project_package_member_filters = true;
    for ([_][]const u8{ identity, shared }) |spelling| {
        try Fixture.write(tmp.dir, project_settings, try Fixture.settings(a, spelling, &.{"!skills/delta-drop-skill.md"}, &.{ "-prompts/delta-registry-denied.md", "!./prompts/delta-drop.md" }));
        Probe.begin(true);
        var narrowed = try Snapshot.load(t.allocator, io, cwd, profile, opts);
        defer narrowed.deinit();
        try Fixture.check(a, &narrowed, true);
        try Probe.expectNone();
    }

    // Unlike a positive member list, omitted and empty delta lists do nothing.
    try Fixture.write(tmp.dir, project_settings, try Fixture.settings(a, shared, null, &.{}));
    Probe.begin(false);
    {
        var staged = try Snapshot.load(t.allocator, io, cwd, profile, opts);
        defer staged.deinit();
        try Fixture.check(a, &staged, false);
    }
    try t.expectEqual([3]usize{ 1, 1, 0 }, Probe.opens);

    const invalid = try Fixture.settings(a, identity, null, &.{"+prompts/delta-drop.md"});
    const raw_invalid = try Fixture.settings(a, shared, null, &.{"+prompts/delta-drop.md"});
    const raw_bang = try Fixture.settings(a, shared, null, &.{"!prompts/delta-unselected.md"});
    const malformed_bang = try Fixture.settings(a, shared, null, &.{"!prompts/**.md"});
    const bang_duplicate = try Fixture.settings(a, shared, null, &.{ "!prompts/delta-drop.md", "-./prompts/delta-drop.md" });
    const bang_duplicate_reverse = try Fixture.settings(a, shared, &.{ "-skills/delta-drop-skill.md", "!./skills/delta-drop-skill.md" }, null);
    const bang_unknown = try Fixture.settings(a, unregistered, null, &.{"!prompts/delta-drop.md"});
    const raw_unknown = try Fixture.settings(a, unregistered, null, &.{"-prompts/delta-drop.md"});
    const relative = try Fixture.settings(a, "../shared", null, &.{"-prompts/delta-drop.md"});
    const invalid_relative = try Fixture.settings(a, "./shared", null, &.{"-prompts/delta-drop.md"});
    const traversal = try Fixture.settings(a, "../../shared", null, &.{"-prompts/delta-drop.md"});
    const Duplicate = struct { source: []const u8, autoload: bool = false, prompts: []const []const u8 };
    const duplicate = try std.json.Stringify.valueAlloc(a, .{ .packages = [_]Duplicate{
        .{ .source = shared, .prompts = &.{"-prompts/delta-drop.md"} },
        .{ .source = identity, .prompts = &.{"-prompts/delta-keep.md"} },
    } }, .{});
    const unrelated = try Fixture.settings(a, unrelated_identity, null, &.{"-prompts/delta-drop.md"});
    for ([_]struct { settings: []const u8, reason: anyerror }{
        .{ .settings = invalid, .reason = error.InvalidPackagePromptFilter },
        .{ .settings = unrelated, .reason = error.UnboundPersonalPackageDelta },
        .{ .settings = raw_invalid, .reason = error.InvalidPackagePromptFilter },
        .{ .settings = raw_bang, .reason = error.InvalidPackagePromptFilter },
        .{ .settings = malformed_bang, .reason = error.InvalidPackagePromptPath },
        .{ .settings = bang_duplicate, .reason = error.DuplicatePackagePromptPath },
        .{ .settings = bang_duplicate_reverse, .reason = error.DuplicatePackageSkillPath },
        .{ .settings = bang_unknown, .reason = error.UnboundPersonalPackageDelta },
        .{ .settings = raw_unknown, .reason = error.UnboundPersonalPackageDelta },
        .{ .settings = relative, .reason = error.UnboundPersonalPackageDelta },
        .{ .settings = invalid_relative, .reason = error.UnsupportedProjectPackageMemberSource },
        .{ .settings = traversal, .reason = error.UnsupportedProjectPackageMemberSource },
        .{ .settings = duplicate, .reason = error.DuplicateProjectPackageMemberSource },
    }) |attempt| {
        try Fixture.write(tmp.dir, project_settings, attempt.settings);
        Probe.begin(true);
        Probe.deny_packages = true;
        try t.expectError(attempt.reason, Snapshot.load(t.allocator, io, cwd, profile, opts));
        try Probe.expectNone();
        try t.expectEqual(@as(usize, 0), Probe.package_attempts);
        try Fixture.check(a, &current, true);
    }

    // A registered personal row withheld by owner policy stays unavailable.
    try Fixture.write(tmp.dir, "profile/settings.json", "{\"packages\":[]}");
    for ([_][]const u8{ raw_delta, bang_delta }) |policy| {
        try Fixture.write(tmp.dir, project_settings, policy);
        Probe.begin(true);
        Probe.deny_packages = true;
        try t.expectError(error.UnboundPersonalPackageDelta, Snapshot.load(t.allocator, io, cwd, profile, opts));
        try Probe.expectNone();
        try t.expectEqual(@as(usize, 0), Probe.package_attempts);
        try Fixture.check(a, &current, true);
    }
    try Fixture.write(tmp.dir, "profile/settings.json", profile_policy);

    // A still-admitted sibling keeps validation of the original manifest.
    try Fixture.write(tmp.dir, "shared/package.json", "{\"name\":\"changed-fixture\",\"pi\":{}}");
    for ([_][]const u8{ raw_delta, bang_delta }) |policy| {
        try Fixture.write(tmp.dir, project_settings, policy);
        Probe.begin(true);
        try t.expectError(error.PackageNameChanged, Snapshot.load(t.allocator, io, cwd, profile, opts));
        try Probe.expectNone();
        try Fixture.check(a, &current, true);
    }
    try Fixture.write(tmp.dir, "shared/package.json", manifest);

    // The delta must never cause a new legacy/null expansion. Bang needs
    // the owner typed proof before even the package root or manifest.
    try Fixture.write(tmp.dir, "profile/settings.json", "{}");
    Probe.begin(true);
    Probe.deny_packages = true;
    try t.expectError(error.ProjectPackageDeltaRequiresTypedMembers, Snapshot.load(t.allocator, io, cwd, profile, opts));
    try Probe.expectNone();
    try t.expectEqual(@as(usize, 0), Probe.package_attempts);
    try Fixture.write(tmp.dir, project_settings, raw_delta);
    Probe.begin(true);
    try t.expectError(error.ProjectPackageDeltaRequiresTypedMembers, Snapshot.load(t.allocator, io, cwd, profile, opts));
    try Probe.expectNone();
    try Fixture.write(tmp.dir, "profile/settings.json", profile_policy);
    try Fixture.write(tmp.dir, project_settings, bang_delta);

    // A disabled installed winner still shadows the whole personal row.
    var shadow = row;
    shadow.skills_enabled = false;
    shadow.prompts_enabled = false;
    try Fixture.write(tmp.dir, "work/.pi/packages.json", try std.json.Stringify.valueAlloc(a, [_]packages.Package{shadow}, .{}));
    for ([_][]const u8{ raw_delta, bang_delta }) |policy| {
        try Fixture.write(tmp.dir, project_settings, policy);
        Probe.begin(true);
        Probe.deny_packages = true;
        try t.expectError(error.UnsupportedProjectPackageMemberField, Snapshot.load(t.allocator, io, cwd, profile, opts));
        try Probe.expectNone();
        try t.expectEqual(@as(usize, 0), Probe.package_attempts);
        try Fixture.check(a, &current, true);
    }

    // Remove the synthetic shadow and recover the same retained typed rule.
    try Fixture.write(tmp.dir, "work/.pi/packages.json", "[]");
    Probe.begin(true);
    var recovered = try Snapshot.load(t.allocator, io, cwd, profile, opts);
    defer recovered.deinit();
    try Probe.expectNone();
    try Fixture.check(a, &recovered, true);
    try t.expectEqualStrings(registry, try tmp.dir.readFileAlloc(plain, "profile/packages.json", a, .limited(16 * 1024)));
    try t.expectEqualStrings(profile_policy, try tmp.dir.readFileAlloc(plain, "profile/settings.json", a, .limited(16 * 1024)));
    try t.expectEqualStrings("[]", try tmp.dir.readFileAlloc(plain, "work/.pi/packages.json", a, .limited(16 * 1024)));
    try t.expectEqualStrings(bang_delta, try tmp.dir.readFileAlloc(plain, project_settings, a, .limited(16 * 1024)));

    // A multi-hit wildcard is only a subtraction from the already explicit
    // owner list. The additional synthetic files are declared and retained
    // here, while the existing manifest-only unselected file stays denied.
    const wildcard_owner = try std.json.Stringify.valueAlloc(a, .{ .packages = [_]Typed{.{
        .source = identity,
        .skills = &.{ "skills/delta-keep-skill.md", "skills/delta-drop-skill.md", "skills/delta-drop-extra-skill.md" },
        .prompts = &.{ "prompts/delta-keep.md", "prompts/delta-drop.md", "prompts/delta-drop-extra.md", "prompts/delta-registry-denied.md" },
    }} }, .{});
    try Fixture.write(tmp.dir, "profile/settings.json", wildcard_owner);
    const wildcard = try Fixture.settings(a, shared, &.{"!skills/delta-drop*.md"}, &.{ "!./prompts/delta-drop*.md", "-prompts/delta-registry-denied.md" });
    try Fixture.write(tmp.dir, project_settings, wildcard);
    for ([_]bool{ false, true }) |trusted| {
        Probe.begin(false);
        opts.trusted = trusted;
        opts.project_package_member_filters = !trusted;
        var inert = try Snapshot.load(t.allocator, io, cwd, profile, opts);
        defer inert.deinit();
        try t.expectEqual(@as(usize, 3), inert.found.len);
        try t.expectEqual(@as(usize, 6), inert.commands.len);
        try t.expectEqualStrings("otherwise admitted extra prompt", (try inert.expand(a, "/delta-drop-extra", "offline", "fixture")).?);
        try t.expectEqual([3]usize{ 2, 2, 0 }, Probe.opens);
        try t.expectEqual(@as(usize, 0), Probe.unselected_attempts);
    }
    opts.project_package_member_filters = true;
    const prefixed_wildcard = try Fixture.settings(a, identity, &.{"!./skills/delta-drop*.md"}, &.{ "-prompts/delta-registry-denied.md", "!prompts/delta-drop*.md" });
    for ([_][]const u8{ wildcard, prefixed_wildcard }) |policy| {
        try Fixture.write(tmp.dir, project_settings, policy);
        Probe.begin(true);
        var narrowed = try Snapshot.load(t.allocator, io, cwd, profile, opts);
        defer narrowed.deinit();
        try Fixture.check(a, &narrowed, true);
        try t.expect((try narrowed.expand(a, "/delta-drop-extra", "offline", "fixture")) == null);
        try Probe.expectNone();
        try t.expect(Probe.kept_attempts > 0 and Probe.package_attempts > 0);
    }
    for ([_]struct { skill_list: ?[]const []const u8 = null, prompt_list: ?[]const []const u8 = null, failure: anyerror }{
        .{ .prompt_list = &.{"!prompts/delta-unselected*.md"}, .failure = error.InvalidPackagePromptFilter },
        .{ .prompt_list = &.{"!PROMPTS/delta-drop*.md"}, .failure = error.InvalidPackagePromptFilter },
        .{ .prompt_list = &.{"!prompts/delta-**.md"}, .failure = error.InvalidPackagePromptPath },
        .{ .prompt_list = &.{ "!prompts/delta-drop*.md", "-./prompts/delta-drop.md" }, .failure = error.DuplicatePackagePromptPath },
        .{ .prompt_list = &.{ "-prompts/delta-drop.md", "!./prompts/delta-drop*.md" }, .failure = error.DuplicatePackagePromptPath },
        .{ .skill_list = &.{ "!skills/delta-drop*.md", "!skills/*extra-skill.md" }, .failure = error.DuplicatePackageSkillPath },
        .{ .skill_list = &.{ "!./skills/delta-drop-extra-skill.md", "!skills/delta-drop*.md" }, .failure = error.DuplicatePackageSkillPath },
    }) |attempt| {
        try Fixture.write(tmp.dir, project_settings, try Fixture.settings(a, shared, attempt.skill_list, attempt.prompt_list));
        Probe.begin(true);
        Probe.deny_packages = true;
        try t.expectError(attempt.failure, Snapshot.load(t.allocator, io, cwd, profile, opts));
        try Probe.expectNone();
        try t.expectEqual(@as(usize, 0), Probe.package_attempts + Probe.kept_attempts);
        try Fixture.check(a, &recovered, true);
    }
    // Full Markdown subtraction still validates the original package
    // manifest identity, but must never probe any selected/denied leaf.
    const all_removed = try Fixture.settings(a, shared, &.{"!skills/*.md"}, &.{"!prompts/*.md"});
    try Fixture.write(tmp.dir, project_settings, all_removed);
    Probe.begin(true);
    Probe.deny_keep = true;
    {
        var exhausted = try Snapshot.load(t.allocator, io, cwd, profile, opts);
        defer exhausted.deinit();
        try t.expectEqual(@as(usize, 0), exhausted.found.len);
        try t.expectEqual(@as(usize, 0), exhausted.commands.len);
    }
    try Probe.expectNone();
    try t.expectEqual(@as(usize, 0), Probe.kept_attempts);
    try t.expect(Probe.package_attempts > 0);
    try Fixture.write(tmp.dir, "shared/package.json", "{\"name\":\"changed-fixture\",\"pi\":{}}");
    Probe.begin(true);
    Probe.deny_keep = true;
    try t.expectError(error.PackageNameChanged, Snapshot.load(t.allocator, io, cwd, profile, opts));
    try Probe.expectNone();
    try t.expectEqual(@as(usize, 0), Probe.kept_attempts);
    try Fixture.write(tmp.dir, "shared/package.json", manifest);
    try Fixture.write(tmp.dir, project_settings, wildcard);
    Probe.begin(true);
    var wildcard_recovered = try Snapshot.load(t.allocator, io, cwd, profile, opts);
    defer wildcard_recovered.deinit();
    try Fixture.check(a, &wildcard_recovered, true);
    try t.expect((try wildcard_recovered.expand(a, "/delta-drop-extra", "offline", "fixture")) == null);
    try Probe.expectNone();
    try t.expectEqualStrings(registry, try tmp.dir.readFileAlloc(plain, "profile/packages.json", a, .limited(16 * 1024)));
    try t.expectEqualStrings(wildcard_owner, try tmp.dir.readFileAlloc(plain, "profile/settings.json", a, .limited(16 * 1024)));
    try t.expectEqualStrings("[]", try tmp.dir.readFileAlloc(plain, "work/.pi/packages.json", a, .limited(16 * 1024)));
    try t.expectEqualStrings(wildcard, try tmp.dir.readFileAlloc(plain, project_settings, a, .limited(16 * 1024)));
}

test "held explicit prompt leaf uses its exact byte cap without widening the shared ordinary reader" {
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const path = try std.fs.path.join(a, &.{ cwd, "selected.md" });
    defer a.free(path);

    const limit = 512 * 1024;
    const body = try a.alloc(u8, limit + 1);
    defer a.free(body);
    @memset(body, 'p');
    try tmp.dir.writeFile(io, .{ .sub_path = "selected.md", .data = body[0..limit] });
    const opts: Options = .{
        .no_context_files = true,
        .no_skills = true,
        .no_prompt_templates = true,
        .no_default_append_system_prompt = true,
        .system_prompt = "Fictional system.",
        .template_args = &.{"./selected.md"},
    };

    var accepted = try Snapshot.load(a, io, cwd, null, opts);
    defer accepted.deinit();
    try t.expectEqual(@as(usize, 1), accepted.templates.len);
    try t.expectEqual(@as(usize, 1), accepted.commands.len);
    const chosen = accepted.templates[0];
    try t.expectEqualStrings("selected", chosen.name);
    try t.expectEqualStrings(path, chosen.path);
    try t.expectEqualStrings(path, accepted.commands[0].sourceInfo.path);
    try t.expectEqualStrings("temporary", accepted.commands[0].sourceInfo.scope);
    try t.expectEqual(@as(usize, limit), chosen.content.len);
    try t.expect(std.mem.eql(u8, body[0..limit], chosen.content));
    // The general held reader used by registered resources stays exclusive.
    try t.expectError(error.StreamTooLong, prompts.loadOrdinaryChild(a, io, tmp.dir, path));

    body[limit - 1] = 0xff;
    try tmp.dir.writeFile(io, .{ .sub_path = "selected.md", .data = body });
    try t.expectError(error.ConfiguredResourceTooLarge, Snapshot.load(a, io, cwd, null, opts));
    try tmp.dir.writeFile(io, .{ .sub_path = "selected.md", .data = body[0..limit] });
    try t.expectError(error.InvalidMarkdown, Snapshot.load(a, io, cwd, null, opts));
    try t.expectEqual(@as(u8, 'p'), chosen.content[limit - 1]);
}

test "held typed package commands report the registered base without changing skill references" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();

    try tmp.dir.createDirPath(io, "work/.pi");
    try tmp.dir.createDirPath(io, "work/vendor/skills/owned-check");
    try tmp.dir.createDirPath(io, "work/vendor/templates/nested");
    const cwd = try tmp.dir.realPathFileAlloc(io, "work", a);
    const package_root = try tmp.dir.realPathFileAlloc(io, "work/vendor", a);
    const package_source = "fictional-base-owner";
    const skill_member = "skills/owned-check/SKILL.md";
    const prompt_member = "templates/nested/owned-review.md";
    const skills_path = try std.fs.path.join(a, &.{ package_root, "skills", "owned-check", "SKILL.md" });
    const prompt_path = try std.fs.path.join(a, &.{ package_root, "templates", "nested", "owned-review.md" });
    // The original held route preserves each whole portable member in the
    // display path, while the legacy route joins one native component at a time.
    const held_skills_path = try std.fs.path.join(a, &.{ package_root, skill_member });
    const held_prompt_path = try std.fs.path.join(a, &.{ package_root, prompt_member });
    const registration: packages.Package = .{ .name = package_source, .path = package_root };
    const registry = try std.json.Stringify.valueAlloc(a, [_]packages.Package{registration}, .{ .emit_null_optional_fields = false });
    const Rule = struct { source: []const u8, skills: []const []const u8, prompts: []const []const u8 };
    const policy = try std.json.Stringify.valueAlloc(a, .{
        .packages = [_]Rule{.{
            .source = try std.fmt.allocPrint(a, "path:{s}", .{package_root}),
            .skills = &.{skill_member},
            .prompts = &.{prompt_member},
        }},
    }, .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "work/.pi/packages.json", .data = registry });
    try tmp.dir.writeFile(io, .{ .sub_path = "work/.pi/settings.json", .data = policy });
    try tmp.dir.writeFile(io, .{
        .sub_path = "work/vendor/package.json",
        .data = "{\"name\":\"fictional-base-owner\",\"pi\":{\"skills\":[\"skills/owned-check/SKILL.md\"],\"prompts\":[\"templates/nested/owned-review.md\"]}}",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "work/vendor/skills/owned-check/SKILL.md",
        .data = "---\nname: owned-check\ndescription: Owned check\n---\nFictional held skill.",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "work/vendor/templates/nested/owned-review.md", .data = "Fictional review $1" });

    var opts: Options = .{
        .trusted = true,
        .no_context_files = true,
        .no_default_append_system_prompt = true,
        .system_prompt = "Fictional system.",
    };
    for ([_]bool{ false, true }) |typed| {
        opts.project_package_member_filters = typed;
        var snap = try Snapshot.load(t.allocator, io, cwd, null, opts);
        defer snap.deinit();
        try t.expectEqual(@as(usize, 2), snap.commands.len);
        const paths = if (typed) [_][]const u8{ held_skills_path, held_prompt_path } else [_][]const u8{ skills_path, prompt_path };
        const names = [_][]const u8{ "skill:owned-check", "owned-review" };
        for (snap.commands, paths, names) |command, expected_path, expected_name| {
            try t.expectEqualStrings(expected_name, command.name);
            try t.expectEqualStrings(expected_path, command.sourceInfo.path);
            try t.expectEqualStrings(package_source, command.sourceInfo.source);
            try t.expectEqualStrings("project", command.sourceInfo.scope);
            try t.expectEqualStrings("package", command.sourceInfo.origin);
            const expected_base = if (typed) package_root else (std.fs.path.dirname(expected_path) orelse return error.TestUnexpectedResult);
            try t.expectEqualStrings(expected_base, command.sourceInfo.baseDir orelse return error.TestUnexpectedResult);
        }
        const prompt_body = (try snap.expand(a, "/owned-review topic", "offline", "fixture")) orelse return error.TestUnexpectedResult;
        try t.expectEqualStrings("Fictional review topic", prompt_body);
        const manual = (try snap.expand(a, "/skill:owned-check two words", "offline", "fixture")) orelse return error.TestUnexpectedResult;
        const reference = "References are relative to ";
        const start = (std.mem.indexOf(u8, manual, reference) orelse return error.TestUnexpectedResult) + reference.len;
        const end = std.mem.indexOfScalarPos(u8, manual, start, '\n') orelse return error.TestUnexpectedResult;
        try t.expect(std.mem.endsWith(u8, manual[start..end], "owned-check."));
        try t.expect(std.mem.endsWith(u8, manual, "\n\nFictional held skill.\n</skill>\n\ntwo words"));
        // Compare the full old invocation against the exact per-lane leaf,
        // not the catalog baseDir or a differently spelled legacy path.
        const expected_manual = try skills.invocation(a, .{
            .name = "owned-check",
            .path = paths[0],
            .content = "---\nname: owned-check\ndescription: Owned check\n---\nFictional held skill.",
        }, cwd, "two words");
        try t.expectEqualStrings(expected_manual, manual);
        try t.expectEqualStrings("Fictional system.", snap.base);
    }

    opts.trusted = false;
    var untrusted = try Snapshot.load(t.allocator, io, cwd, null, opts);
    defer untrusted.deinit();
    try t.expectEqual(@as(usize, 0), untrusted.commands.len);
}

test "automatic prompt basename rules withhold ordinary bodies in both admitted scopes" {
    const t = std.testing;
    const plain = t.io;
    const Probe = struct {
        const leaves = [_][]const u8{
            "owner-drop.md",
            "owner-guard.md",
            "project-drop.md",
            "project-guard.md",
            "owner-keep.md",
            "project-keep.md",
        };
        threadlocal var stats: [leaves.len]usize = [_]usize{0} ** leaves.len;
        threadlocal var opens: [leaves.len]usize = [_]usize{0} ** leaves.len;

        fn reset() void {
            @memset(&stats, 0);
            @memset(&opens, 0);
        }

        fn index(path: []const u8) ?usize {
            const leaf = std.fs.path.basename(path);
            for (leaves, 0..) |name, i| {
                if (std.mem.eql(u8, leaf, name)) return i;
            }
            return null;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (index(path)) |i| stats[i] += 1;
            return std.testing.io.vtable.dirStatFile(userdata, dir, path, flags);
        }

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (index(path)) |i| opens[i] += 1;
            return std.testing.io.vtable.dirOpenFile(userdata, dir, path, flags);
        }

        fn denied() !void {
            for (stats[0..4], opens[0..4]) |s, o| {
                try std.testing.expectEqual(@as(usize, 0), s);
                try std.testing.expectEqual(@as(usize, 0), o);
            }
        }

        fn expected(snap: *const Snapshot, command: []const u8, body: []const u8) !void {
            const expanded = (try snap.expand(std.testing.allocator, command, "fictional-model", "fictional-provider")) orelse
                return error.TestUnexpectedResult;
            defer std.testing.allocator.free(expanded);
            try std.testing.expectEqualStrings(body, expanded);
        }
    };

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    try tmp.dir.createDirPath(plain, "profile/prompts");
    try tmp.dir.createDirPath(plain, "work/.pi/prompts");
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const project = try tmp.dir.realPathFileAlloc(plain, "work", a);
    for ([_][]const u8{
        "profile/prompts/owner-drop.md",
        "profile/prompts/owner-guard.md",
        "work/.pi/prompts/project-drop.md",
        "work/.pi/prompts/project-guard.md",
    }) |path| try tmp.dir.writeFile(plain, .{ .sub_path = path, .data = "\xff" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "profile/prompts/owner-keep.md", .data = "Fictional owner basename $1" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "work/.pi/prompts/project-keep.md", .data = "Fictional project basename $1" });

    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.open;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    defer Probe.reset();
    const opts: Options = .{
        .trusted = true,
        .no_context_files = true,
        .no_skills = true,
        .no_default_append_system_prompt = true,
        .system_prompt = "Fictional instructions.",
    };
    for ([_]struct { profile: []const u8, project: []const u8 }{
        .{
            .profile = "{\"prompts\":[\"!owner-*.md\",\"+owner-keep.md\",\"-owner-guard.md\",\"+prompts/owner-guard.md\"]}",
            .project = "{\"prompts\":[\"!project-*.md\",\"+prompts/project-keep.md\",\"-prompts/project-guard.md\",\"+project-guard.md\"]}",
        },
        .{
            .profile = "{\"prompts\":[\"+prompts/owner-guard.md\",\"-owner-guard.md\",\"+owner-keep.md\",\"!owner-*.md\"]}",
            .project = "{\"prompts\":[\"+project-guard.md\",\"-prompts/project-guard.md\",\"+prompts/project-keep.md\",\"!project-*.md\"]}",
        },
    }, 0..) |generation, i| {
        try tmp.dir.writeFile(plain, .{ .sub_path = "profile/settings.json", .data = generation.profile });
        try tmp.dir.writeFile(plain, .{ .sub_path = "work/.pi/settings.json", .data = generation.project });
        Probe.reset();
        var current = try Snapshot.load(t.allocator, io, project, profile, opts);
        defer current.deinit();
        try Probe.denied();
        try t.expect(Probe.opens[4] > 0 and Probe.opens[5] > 0);
        try Probe.expected(&current, "/owner-keep token", "Fictional owner basename token");
        try Probe.expected(&current, "/project-keep token", "Fictional project basename token");
        for ([_][]const u8{ "owner-drop", "owner-guard", "project-drop", "project-guard" }) |name| {
            for (current.commands) |command| try t.expect(!std.mem.eql(u8, name, command.name));
        }
        if (i == 1) {
            try tmp.dir.writeFile(plain, .{ .sub_path = "work/.pi/settings.json", .data = "{\"prompts\":[false]}" });
            Probe.reset();
            try t.expectError(error.InvalidConfiguredPromptPath, Snapshot.load(t.allocator, io, project, profile, opts));
            try Probe.denied();
            try Probe.expected(&current, "/owner-keep token", "Fictional owner basename token");
            try Probe.expected(&current, "/project-keep token", "Fictional project basename token");
        }
    }
}

test "conventional prompt rules use held settings and preserve the last staged expansion" {
    const t = std.testing;
    const plain = t.io;
    const PromptProbe = struct {
        const watch = [_][]const u8{
            "owner-drop.md", "project-drop.md", "project-pattern.md", "project-keep.md",
            "shared.md",     "guarded.md",      "not-admitted.md",    "bad-body.md",
        };
        threadlocal var stat_counts: [watch.len]usize = [_]usize{0} ** watch.len;
        threadlocal var open_counts: [watch.len]usize = [_]usize{0} ** watch.len;
        threadlocal var profile_base: []const u8 = "";
        threadlocal var project_base: []const u8 = "";
        threadlocal var profile_dir: ?Io.Dir = null;
        threadlocal var project_dir: ?Io.Dir = null;
        threadlocal var profile_reads: usize = 0;
        threadlocal var project_reads: usize = 0;
        threadlocal var first_body_uses_capture: bool = true;

        fn reset(profile: []const u8, project: []const u8) void {
            @memset(&stat_counts, 0);
            @memset(&open_counts, 0);
            profile_base = profile;
            project_base = project;
            profile_dir = null;
            project_dir = null;
            profile_reads = 0;
            project_reads = 0;
            first_body_uses_capture = true;
        }

        fn slot(path: []const u8) ?usize {
            const leaf = std.fs.path.basename(path);
            for (watch, 0..) |name, i| {
                if (std.mem.eql(u8, leaf, name)) return i;
            }
            return null;
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            const opened = try std.testing.io.vtable.dirOpenDir(userdata, dir, path, flags);
            if (profile_dir) |old| {
                if (old.handle == opened.handle) profile_dir = null;
            }
            if (project_dir) |old| {
                if (old.handle == opened.handle) project_dir = null;
            }
            if (std.mem.eql(u8, path, profile_base)) profile_dir = opened;
            if (std.mem.eql(u8, path, project_base)) project_dir = opened;
            return opened;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (slot(path)) |i| stat_counts[i] += 1;
            if (std.mem.eql(u8, path, "settings.json")) {
                if (profile_dir) |held| {
                    if (held.handle == dir.handle) profile_reads += 1;
                }
                if (project_dir) |held| {
                    if (held.handle == dir.handle) project_reads += 1;
                }
            }
            return std.testing.io.vtable.dirStatFile(userdata, dir, path, flags);
        }

        fn openFile(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (slot(path)) |i| {
                open_counts[i] += 1;
                if (i == 0 and profile_reads != 1) first_body_uses_capture = false;
                if (i >= 1 and i <= 3 and project_reads != 1) first_body_uses_capture = false;
            }
            return std.testing.io.vtable.dirOpenFile(userdata, dir, path, flags);
        }

        fn unopened(i: usize) !void {
            try std.testing.expectEqual(@as(usize, 0), stat_counts[i]);
            try std.testing.expectEqual(@as(usize, 0), open_counts[i]);
        }

        fn expansion(snap: *const Snapshot, input: []const u8, expected: []const u8) !void {
            const expanded = (try snap.expand(std.testing.allocator, input, "fictional-model", "fictional-provider")) orelse
                return error.TestUnexpectedResult;
            defer std.testing.allocator.free(expanded);
            try std.testing.expectEqualStrings(expected, expanded);
        }

        fn missing(snap: *const Snapshot, name: []const u8) !void {
            if (try snap.expand(std.testing.allocator, name, "fictional-model", "fictional-provider")) |unexpected| {
                defer std.testing.allocator.free(unexpected);
                return error.TestUnexpectedResult;
            }
            for (snap.commands) |cmd| try std.testing.expect(!std.mem.eql(u8, name[1..], cmd.name));
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    for ([_][]const u8{
        "profile/prompts",   "profile/package-owned/prompts", "work/.pi/prompts",
        "work/explicit-dir", "empty/.pi/prompts",             "empty/.pi/selected",
    }) |dir| try tmp.dir.createDirPath(plain, dir);

    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const project = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const project_base = try std.fs.path.join(a, &.{ project, ".pi" });
    const profile_settings = "profile/settings.json";
    const project_settings = "work/.pi/settings.json";
    const staged = [_]struct { path: []const u8, payload: []const u8 }{
        .{ .path = "profile/prompts/shared.md", .payload = "Fictional owner $1" },
        .{ .path = "profile/prompts/owner-drop.md", .payload = "Fictional owner exclusion" },
        .{ .path = "work/.pi/prompts/shared.md", .payload = "Fictional project $1" },
        .{ .path = "work/.pi/prompts/guarded.md", .payload = "Fictional conventional guard" },
        .{ .path = "work/.pi/prompts/project-drop.md", .payload = "Fictional project exclusion" },
        .{ .path = "work/.pi/prompts/project-pattern.md", .payload = "Fictional pattern exclusion" },
        .{ .path = "work/.pi/prompts/project-keep.md", .payload = "Fictional lifted inclusion" },
        .{ .path = "work/explicit-file.md", .payload = "Fictional closed explicit file" },
        .{ .path = "work/explicit-dir/guarded.md", .payload = "Fictional explicit guard" },
        .{ .path = "profile/package-owned/prompts/registered-marker.md", .payload = "Fictional registered marker" },
        .{ .path = "empty/.pi/selected/after-empty.md", .payload = "Fictional declared fallback" },
    };
    for (staged) |entry| try tmp.dir.writeFile(plain, .{ .sub_path = entry.path, .data = entry.payload });
    try tmp.dir.writeFile(plain, .{ .sub_path = project_settings, .data = "{}" });

    var table = plain.vtable.*;
    table.dirOpenDir = PromptProbe.openDir;
    table.dirStatFile = PromptProbe.stat;
    table.dirOpenFile = PromptProbe.openFile;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    defer PromptProbe.reset("", "");

    const opts: Options = .{
        .trusted = true,
        .no_context_files = true,
        .no_skills = true,
        .no_default_append_system_prompt = true,
        .system_prompt = "Fictional instructions.",
        .template_args = &.{ "./explicit-file.md", "./explicit-dir" },
    };
    PromptProbe.reset(profile, project_base);
    var initial = try Snapshot.load(t.allocator, io, project, profile, opts);
    defer initial.deinit();
    try PromptProbe.expansion(&initial, "/shared token", "Fictional project token");
    try PromptProbe.expansion(&initial, "/guarded", "Fictional explicit guard");
    try t.expect(PromptProbe.open_counts[0] > 0 and PromptProbe.open_counts[1] > 0);
    try t.expect(PromptProbe.first_body_uses_capture);
    // Missing profile settings is a completed optional capture, not a retry.
    try t.expectEqual(@as(usize, 1), PromptProbe.profile_reads);
    try t.expectEqual(@as(usize, 1), PromptProbe.project_reads);

    const registration: packages.Package = .{
        .name = "fixture-prompt-package",
        .path = try tmp.dir.realPathFileAlloc(plain, "profile/package-owned", a),
    };
    try tmp.dir.writeFile(plain, .{
        .sub_path = "profile/packages.json",
        .data = try std.json.Stringify.valueAlloc(a, [_]packages.Package{registration}, .{ .emit_null_optional_fields = false }),
    });
    try tmp.dir.writeFile(plain, .{
        .sub_path = "profile/package-owned/package.json",
        .data = "{\"name\":\"fixture-prompt-package\",\"pi\":{\"prompts\":[\"prompts/registered-marker.md\"]}}",
    });
    try tmp.dir.writeFile(plain, .{
        .sub_path = profile_settings,
        .data = "{\"prompts\":[\"-prompts/owner-drop.md\",\"-prompts/registered-marker.md\"]}",
    });
    const deny_first = "{\"prompts\":[\"prompts\",\"!prompts/project-*.md\",\"-prompts/shared.md\",\"+prompts/shared.md\"," ++
        "\"-prompts/project-drop.md\",\"+prompts/project-drop.md\",\"+prompts/project-keep.md\"," ++
        "\"-prompts/guarded.md\",\"-prompts/explicit-file.md\",\"+prompts/not-admitted.md\"]}";
    const include_first = "{\"prompts\":[\"prompts\",\"!prompts/project-*.md\",\"+prompts/shared.md\",\"-prompts/shared.md\"," ++
        "\"+prompts/project-drop.md\",\"-prompts/project-drop.md\",\"+prompts/project-keep.md\"," ++
        "\"-prompts/guarded.md\",\"-prompts/explicit-file.md\",\"+prompts/not-admitted.md\"]}";
    for ([_][]const u8{ deny_first, include_first }, 0..) |generation, i| {
        try tmp.dir.writeFile(plain, .{ .sub_path = project_settings, .data = generation });
        PromptProbe.reset(profile, project_base);
        var current = try Snapshot.load(t.allocator, io, project, profile, opts);
        defer current.deinit();
        try PromptProbe.expansion(&current, "/shared token", "Fictional owner token");
        try PromptProbe.expansion(&current, "/guarded", "Fictional explicit guard");
        try PromptProbe.expansion(&current, "/explicit-file", "Fictional closed explicit file");
        try PromptProbe.expansion(&current, "/registered-marker", "Fictional registered marker");
        try PromptProbe.expansion(&current, "/project-keep", "Fictional lifted inclusion");
        for ([_][]const u8{ "/owner-drop", "/project-drop", "/project-pattern", "/not-admitted" }) |name|
            try PromptProbe.missing(&current, name);
        for ([_]usize{ 0, 1, 2, 6 }) |index| try PromptProbe.unopened(index);
        try t.expectEqual(@as(usize, 1), PromptProbe.open_counts[4]);
        try t.expectEqual(@as(usize, 1), PromptProbe.open_counts[5]);
        try t.expectEqual(@as(usize, 1), PromptProbe.profile_reads);
        try t.expectEqual(@as(usize, 1), PromptProbe.project_reads);
        try t.expect(PromptProbe.first_body_uses_capture);

        if (i == 1) {
            try tmp.dir.writeFile(plain, .{ .sub_path = "work/.pi/prompts/bad-body.md", .data = "\xff" });
            try tmp.dir.writeFile(plain, .{ .sub_path = project_settings, .data = "{\"prompts\":[false]}" });
            PromptProbe.reset(profile, project_base);
            // The same staging call as reload cannot produce a replacement.
            try t.expectError(error.InvalidConfiguredPromptPath, Snapshot.load(t.allocator, io, project, profile, opts));
            try PromptProbe.unopened(7);
            try t.expectEqual(@as(usize, 1), PromptProbe.project_reads);
            try PromptProbe.expansion(&current, "/shared token", "Fictional owner token");
            try PromptProbe.expansion(&current, "/project-keep", "Fictional lifted inclusion");
            try PromptProbe.missing(&current, "/project-drop");
        }
    }

    var restricted = opts;
    restricted.trusted = false;
    PromptProbe.reset(profile, project_base);
    var untrusted = try Snapshot.load(t.allocator, io, project, profile, restricted);
    defer untrusted.deinit();
    try PromptProbe.expansion(&untrusted, "/shared token", "Fictional owner token");
    try PromptProbe.missing(&untrusted, "/project-keep");
    try t.expectEqual(@as(usize, 0), PromptProbe.project_reads);
    try PromptProbe.unopened(7);

    restricted = opts;
    restricted.no_prompt_templates = true;
    PromptProbe.reset(profile, project_base);
    var disabled = try Snapshot.load(t.allocator, io, project, profile, restricted);
    defer disabled.deinit();
    try PromptProbe.expansion(&disabled, "/explicit-file", "Fictional closed explicit file");
    try PromptProbe.expansion(&disabled, "/guarded", "Fictional explicit guard");
    try PromptProbe.missing(&disabled, "/shared");
    try PromptProbe.missing(&disabled, "/registered-marker");
    try t.expectEqual(@as(usize, 0), PromptProbe.profile_reads);
    try t.expectEqual(@as(usize, 0), PromptProbe.project_reads);

    const empty_project = try tmp.dir.realPathFileAlloc(plain, "empty", a);
    const empty_base = try std.fs.path.join(a, &.{ empty_project, ".pi" });
    try tmp.dir.writeFile(plain, .{
        .sub_path = "empty/.pi/settings.json",
        .data = "{\"prompts\":[\"selected/after-empty.md\"]}",
    });
    restricted = opts;
    restricted.template_args = &.{};
    PromptProbe.reset("", empty_base);
    var empty = try Snapshot.load(t.allocator, io, empty_project, null, restricted);
    defer empty.deinit();
    try PromptProbe.expansion(&empty, "/after-empty", "Fictional declared fallback");
    try t.expectEqual(@as(usize, 1), PromptProbe.project_reads);
}

test "marked prompt comparison folds only the validated single and double leading dot pair" {
    const t = std.testing;
    for ([_][]const u8{ "name.md", "prompts", "nested/prompt.md", "nested/directory" }) |suffix| {
        const first = try std.fmt.allocPrint(t.allocator, "./{s}", .{suffix});
        defer t.allocator.free(first);
        const second = try std.fmt.allocPrint(t.allocator, "././{s}", .{suffix});
        defer t.allocator.free(second);
        const third = try std.fmt.allocPrint(t.allocator, "./././{s}", .{suffix});
        defer t.allocator.free(third);
        try t.expectEqualStrings(first, markedPromptComparisonKey(first));
        try t.expectEqualStrings(first, markedPromptComparisonKey(second));
        try t.expectEqualStrings(third, markedPromptComparisonKey(third));
        try t.expectEqualStrings(suffix, markedPromptComparisonKey(suffix));
    }
    for ([_][]const u8{
        "name",      "name.md",    "./",       "././",          "././.hidden.md", "././name/..", "././a//b",   "././directory/",
        "././a/./b", "././con.md", "././a\\b", ".\\.\\name.md", "/name.md",       "C:/name.md",  "../name.md",
    }) |raw| try t.expectEqualStrings(raw, markedPromptComparisonKey(raw));
    try t.expect(!eq(markedPromptComparisonKey("./one.md"), markedPromptComparisonKey("././two.md")));
}

test "marked prompt regular file key admits only the three portable single component spellings" {
    const t = std.testing;
    for ([_][]const u8{ "name.md", "./name.md", "././name.md" }) |raw| {
        try t.expect(pathArg(raw));
        try t.expectEqualStrings("name.md", markedPromptRegularFileKey(raw) orelse return error.TestUnexpectedResult);
    }
    for ([_][]const u8{
        "name",         "./name",     "././name",   "./././name.md",
        "./.hidden.md", ".md",        "././.md",    "con.md",
        "././name.md/", "../name.md", "name.MD",    "././name\\file.md",
        ".\\name.md",   "/name.md",   "C:/name.md",
    }) |raw| try t.expect(markedPromptRegularFileKey(raw) == null);
    try t.expect(!eq(markedPromptRegularFileKey("name.md").?, markedPromptRegularFileKey("./other.md").?));
}

test "marked prompt regular file key retains complete portable nested file identities" {
    const t = std.testing;
    for ([_][]const u8{ "sub/name.md", "other/name.md", "sub/deeper/name.md", "a/b/c/d/e/f/g/h.md" }) |suffix| {
        const first = try std.fmt.allocPrint(t.allocator, "./{s}", .{suffix});
        defer t.allocator.free(first);
        const second = try std.fmt.allocPrint(t.allocator, "././{s}", .{suffix});
        defer t.allocator.free(second);
        try t.expectEqualStrings(suffix, markedPromptRegularFileKey(suffix).?);
        try t.expectEqualStrings(suffix, markedPromptRegularFileKey(first).?);
        try t.expectEqualStrings(suffix, markedPromptRegularFileKey(second).?);
    }
    try t.expect(!eq(markedPromptRegularFileKey("sub/name.md").?, markedPromptRegularFileKey("./other/name.md").?));
    for ([_][]const u8{
        "./././sub/name.md", "sub/../name.md", "sub//name.md",         "sub/./name.md", "/sub/name.md", "./sub/.hidden.md",
        "./sub/name.md/",    "sub\\name.md",   "a/b/c/d/e/f/g/h/i.md", "sub/name.MD",   "sub/dir",
    }) |raw| try t.expect(markedPromptRegularFileKey(raw) == null);
}

test "repeated exact marked prompt files and directories are admitted once per reload" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    const live_state = @import("live_state.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    try tmp.dir.createDirPath(plain, "work/m04-dedup-directory");
    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);

    const Fixture = struct {
        fn bodies(dir: Io.Dir, selected: []const u8, child: []const u8) !void {
            try dir.writeFile(t.io, .{ .sub_path = "work/m04-dedup-marked.md", .data = selected });
            try dir.writeFile(t.io, .{ .sub_path = "work/m04-dedup-directory/m04-dedup-child.md", .data = child });
            try dir.writeFile(t.io, .{ .sub_path = "work/m04-dedup-other.md", .data = "distinct owned body" });
        }

        fn expectBodies(alloc: Allocator, snapshot: *const Snapshot, selected: []const u8, child: []const u8) !void {
            try t.expectEqual(@as(usize, 3), snapshot.commands.len);
            for (snapshot.commands, [_][]const u8{ "m04-dedup-marked", "m04-dedup-child", "m04-dedup-other" }) |command, name| {
                try t.expectEqualStrings(name, command.name);
                try t.expectEqualStrings("cli", command.sourceInfo.source);
                try t.expectEqualStrings("temporary", command.sourceInfo.scope);
            }
            try t.expectEqualStrings(selected, (try snapshot.expand(alloc, "/m04-dedup-marked", "offline", "fixture")) orelse return error.TestUnexpectedResult);
            try t.expectEqualStrings(child, (try snapshot.expand(alloc, "/m04-dedup-child", "offline", "fixture")) orelse return error.TestUnexpectedResult);
            try t.expectEqualStrings("distinct owned body", (try snapshot.expand(alloc, "/m04-dedup-other", "offline", "fixture")) orelse return error.TestUnexpectedResult);
            try t.expectEqualStrings(selected, (try snapshot.initialTemplate(alloc, "m04-dedup-marked", "offline", "fixture")) orelse return error.TestUnexpectedResult);
            try t.expect((try snapshot.initialTemplate(alloc, "./m04-dedup-marked.md", "offline", "fixture")) == null);
        }
    };

    const Probe = struct {
        threadlocal var opens: [4]usize = .{ 0, 0, 0, 0 };
        threadlocal var refuse_first = false;

        fn reset(deny_first: bool) void {
            opens = .{ 0, 0, 0, 0 };
            refuse_first = deny_first;
        }

        fn openFile(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            const leaf = std.fs.path.basename(path);
            for ([_][]const u8{ "m04-dedup-marked.md", "m04-dedup-child.md", "m04-dedup-other.md" }, 0..) |expected, i| {
                if (!eq(leaf, expected)) continue;
                opens[i] += 1;
                if (i == 0 and refuse_first) return error.AccessDenied;
                break;
            }
            return t.io.vtable.dirOpenFile(userdata, dir, path, opts);
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            const leaf = std.fs.path.basename(path);
            if (eq(leaf, "m04-dedup-directory") or eq(leaf, "m04-dedup-folder.md")) opens[3] += 1;
            return t.io.vtable.dirOpenDir(userdata, dir, path, opts);
        }
    };

    const selectors = [_][]const u8{
        "./m04-dedup-marked.md",
        "./m04-dedup-directory",
        "./m04-dedup-other.md",
        "./m04-dedup-marked.md",
        "./m04-dedup-directory",
        "././m04-dedup-marked.md",
        "./m04-dedup-marked.md",
        "././m04-dedup-directory",
        "m04-dedup-marked.md",
    };
    const reversed = [_][]const u8{
        "././m04-dedup-marked.md",
        "././m04-dedup-directory",
        "./m04-dedup-other.md",
        "././m04-dedup-marked.md",
        "././m04-dedup-directory",
        "./m04-dedup-marked.md",
        "./m04-dedup-directory",
        "././m04-dedup-marked.md",
        "m04-dedup-marked.md",
    };
    const bare_first = [_][]const u8{
        "m04-dedup-marked.md",
        "./m04-dedup-directory",
        "./m04-dedup-other.md",
        "./m04-dedup-marked.md",
        "./m04-dedup-directory",
        "././m04-dedup-marked.md",
        "././m04-dedup-directory",
        "m04-dedup-marked.md",
    };
    const opts: Options = .{
        .no_context_files = true,
        .no_skills = true,
        .no_prompt_templates = true,
        .template_args = &selectors,
        .system_prompt = "Owned system fiction.",
        .no_default_append_system_prompt = true,
    };
    var table = plain.vtable.*;
    table.dirOpenFile = Probe.openFile;
    table.dirOpenDir = Probe.openDir;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    defer Probe.reset(false);

    for ([_][]const []const u8{ &selectors, &reversed, &bare_first }) |order| {
        var order_opts = opts;
        order_opts.template_args = order;
        try Fixture.bodies(tmp.dir, "first marked body", "first directory body");
        Probe.reset(true);
        try t.expectError(error.AccessDenied, Snapshot.load(gpa, io, cwd, null, order_opts));
        try t.expectEqualSlices(usize, &.{ 1, 0, 0, 0 }, &Probe.opens);

        Probe.reset(false);
        var current = try Snapshot.load(gpa, io, cwd, null, order_opts);
        defer current.deinit();
        // All three approved regular-file spellings and the directory pair
        // share one successful open per snapshot, independent of first spelling.
        try t.expectEqualSlices(usize, &.{ 1, 1, 1, 1 }, &Probe.opens);
        try Fixture.expectBodies(a, &current, "first marked body", "first directory body");

        var owned_system: ?[]u8 = try current.systemPrompt(gpa, null);
        defer if (owned_system) |bytes| gpa.free(bytes);
        var owned_context: ?[]u8 = null;
        defer if (owned_context) |bytes| gpa.free(bytes);
        var cfg = @import("../agent/loop.zig").AgentConfig{ .system_prompt = owned_system.?, .context_prompt = current.context_prompt };
        var model: ?[]const u8 = null;
        var model_owned = false;
        var live: live_state.LiveState = .{
            .gpa = gpa,
            .io = io,
            .cwd = cwd,
            .agent_dir = null,
            .snapshot = &current,
            .agent_cfg = &cfg,
            .owned_system = &owned_system,
            .owned_context = &owned_context,
            .model_display = &model,
            .model_display_owned = &model_owned,
        };

        try Fixture.bodies(tmp.dir, "\xff", "withheld directory body");
        Probe.reset(false);
        try t.expectError(error.InvalidMarkdown, live_state.applyReload(&live));
        try t.expectEqualSlices(usize, &.{ 1, 0, 0, 0 }, &Probe.opens);
        try Fixture.expectBodies(a, &current, "first marked body", "first directory body");

        try Fixture.bodies(tmp.dir, "fresh marked body", "fresh directory body");
        Probe.reset(false);
        const summary = try live_state.applyReload(&live);
        defer gpa.free(summary);
        try t.expectEqualStrings("Reloaded: 0 context file(s), 0 skill(s), 3 template(s)", summary);
        try t.expectEqualSlices(usize, &.{ 1, 1, 1, 1 }, &Probe.opens);
        try Fixture.expectBodies(a, &current, "fresh marked body", "fresh directory body");
    }

    // A third dot prefix still opens separately. A genuinely distinct
    // same-name FILE is also read, and must not replace the first template.
    try tmp.dir.createDirPath(plain, "work/m04-dedup-collision");
    try tmp.dir.writeFile(plain, .{ .sub_path = "work/m04-dedup-collision/m04-dedup-marked.md", .data = "later colliding body" });
    const distinct = [_][]const u8{
        "././m04-dedup-marked.md",
        "./m04-dedup-marked.md",
        "./././m04-dedup-marked.md",
        "m04-dedup-marked.md",
        "./m04-dedup-directory",
        "././m04-dedup-directory",
        "./././m04-dedup-directory",
        "./m04-dedup-other.md",
        "./m04-dedup-collision/m04-dedup-marked.md",
        "m04-dedup-marked",
    };
    var distinct_opts = opts;
    distinct_opts.template_args = &distinct;
    Probe.reset(false);
    var separate = try Snapshot.load(gpa, io, cwd, null, distinct_opts);
    defer separate.deinit();
    try t.expectEqualSlices(usize, &.{ 3, 2, 1, 2 }, &Probe.opens);
    try Fixture.expectBodies(a, &separate, "fresh marked body", "fresh directory body");

    // A bare .md directory remains distinct from the existing dotted pair.
    // The successful directory classification must not install a FILE key.
    try tmp.dir.createDirPath(plain, "work/m04-dedup-folder.md");
    try tmp.dir.writeFile(plain, .{ .sub_path = "work/m04-dedup-folder.md/m04-dedup-child.md", .data = "folder child body" });
    const folder_bare = [_][]const u8{ "m04-dedup-folder.md", "./m04-dedup-folder.md", "././m04-dedup-folder.md" };
    const folder_dotted = [_][]const u8{ "./m04-dedup-folder.md", "././m04-dedup-folder.md", "m04-dedup-folder.md" };
    const folder_doubled = [_][]const u8{ "././m04-dedup-folder.md", "m04-dedup-folder.md", "./m04-dedup-folder.md" };
    for ([_][]const []const u8{ &folder_bare, &folder_dotted, &folder_doubled }) |folder_order| {
        var folder_opts = opts;
        folder_opts.template_args = folder_order;
        Probe.reset(false);
        var folder_snapshot = try Snapshot.load(gpa, io, cwd, null, folder_opts);
        defer folder_snapshot.deinit();
        try t.expectEqualSlices(usize, &.{ 0, 2, 0, 2 }, &Probe.opens);
        try t.expectEqual(@as(usize, 1), folder_snapshot.commands.len);
        try t.expectEqualStrings("folder child body", (try folder_snapshot.expand(a, "/m04-dedup-child", "offline", "fixture")) orelse return error.TestUnexpectedResult);
    }

    // Explicit skills still visit every original spelling; the new key is
    // marked-prompt-only, not a general path alias.
    try tmp.dir.writeFile(plain, .{ .sub_path = "work/m04-dedup-marked.md", .data = "---\nname: m04-dedup-skill\ndescription: Fictional skill\n---\nFictional skill body" });
    var skill_opts = opts;
    skill_opts.template_args = &.{};
    skill_opts.skill_args = &.{ "m04-dedup-marked.md", "./m04-dedup-marked.md", "././m04-dedup-marked.md" };
    Probe.reset(false);
    var skill_snapshot = try Snapshot.load(gpa, io, cwd, null, skill_opts);
    defer skill_snapshot.deinit();
    try t.expectEqualSlices(usize, &.{ 3, 0, 0, 0 }, &Probe.opens);
    try t.expectEqual(@as(usize, 1), skill_snapshot.found.len);
    try t.expectEqualStrings("m04-dedup-skill", skill_snapshot.found[0].name);
}

test "nested marked prompt regular file identities preserve full paths and last good across reload" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    const live_state = @import("live_state.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    try tmp.dir.createDirPath(plain, "work/sub/m04-nested-folder.md");
    try tmp.dir.createDirPath(plain, "work/other");
    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const sub_file = try std.fs.path.join(a, &.{ cwd, "sub", "m04-nested-shared.md" });
    const other_file = try std.fs.path.join(a, &.{ cwd, "other", "m04-nested-shared.md" });

    const Fixture = struct {
        fn bodies(dir: Io.Dir, selected: []const u8) !void {
            try dir.writeFile(t.io, .{ .sub_path = "work/sub/m04-nested-shared.md", .data = selected });
            try dir.writeFile(t.io, .{ .sub_path = "work/other/m04-nested-shared.md", .data = "other fictional shared body" });
            try dir.writeFile(t.io, .{ .sub_path = "work/sub/m04-nested-folder.md/m04-nested-child.md", .data = "nested directory body" });
            try dir.writeFile(t.io, .{ .sub_path = "work/sub/m04-nested-unique.md", .data = "distinct fictional sibling" });
        }

        fn expectBodies(alloc: Allocator, snapshot: *const Snapshot, selected: []const u8, selected_path: []const u8) !void {
            try t.expectEqual(@as(usize, 3), snapshot.commands.len);
            for (snapshot.commands, [_][]const u8{ "m04-nested-shared", "m04-nested-child", "m04-nested-unique" }) |command, name| {
                try t.expectEqualStrings(name, command.name);
                try t.expectEqualStrings("cli", command.sourceInfo.source);
                try t.expectEqualStrings("temporary", command.sourceInfo.scope);
            }
            try t.expectEqualStrings(selected_path, snapshot.commands[0].sourceInfo.path);
            try t.expectEqualStrings(selected, (try snapshot.expand(alloc, "/m04-nested-shared", "offline", "fixture")) orelse return error.TestUnexpectedResult);
            try t.expectEqualStrings("nested directory body", (try snapshot.expand(alloc, "/m04-nested-child", "offline", "fixture")) orelse return error.TestUnexpectedResult);
            try t.expectEqualStrings("distinct fictional sibling", (try snapshot.expand(alloc, "/m04-nested-unique", "offline", "fixture")) orelse return error.TestUnexpectedResult);
            try t.expectEqualStrings(selected, (try snapshot.initialTemplate(alloc, "m04-nested-shared", "offline", "fixture")) orelse return error.TestUnexpectedResult);
            try t.expect((try snapshot.initialTemplate(alloc, "sub/m04-nested-shared.md", "offline", "fixture")) == null);
        }
    };
    const Probe = struct {
        threadlocal var opens: [4]usize = .{ 0, 0, 0, 0 };
        threadlocal var refuse_first = false;

        fn reset(deny_first: bool) void {
            opens = .{ 0, 0, 0, 0 };
            refuse_first = deny_first;
        }

        fn openFile(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            const leaf = std.fs.path.basename(path);
            for ([_][]const u8{ "m04-nested-shared.md", "m04-nested-child.md", "m04-nested-unique.md" }, 0..) |expected, i| {
                if (!eq(leaf, expected)) continue;
                opens[i] += 1;
                if (i == 0 and refuse_first) return error.AccessDenied;
                break;
            }
            return t.io.vtable.dirOpenFile(userdata, dir, path, opts);
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (eq(std.fs.path.basename(path), "m04-nested-folder.md")) opens[3] += 1;
            return t.io.vtable.dirOpenDir(userdata, dir, path, opts);
        }
    };

    const bare_first = [_][]const u8{
        "sub/m04-nested-shared.md", "./sub/m04-nested-shared.md", "././sub/m04-nested-shared.md", "other/m04-nested-shared.md",
        "sub/m04-nested-folder.md", "./sub/m04-nested-folder.md", "././sub/m04-nested-folder.md", "sub/m04-nested-unique.md",
    };
    const dotted_first = [_][]const u8{
        "./sub/m04-nested-shared.md", "././sub/m04-nested-shared.md", "sub/m04-nested-shared.md", "./other/m04-nested-shared.md",
        "./sub/m04-nested-folder.md", "././sub/m04-nested-folder.md", "sub/m04-nested-folder.md", "sub/m04-nested-unique.md",
    };
    const doubled_first = [_][]const u8{
        "././sub/m04-nested-shared.md", "sub/m04-nested-shared.md", "./sub/m04-nested-shared.md", "././other/m04-nested-shared.md",
        "././sub/m04-nested-folder.md", "sub/m04-nested-folder.md", "./sub/m04-nested-folder.md", "sub/m04-nested-unique.md",
    };
    const opts: Options = .{
        .no_context_files = true,
        .no_skills = true,
        .no_prompt_templates = true,
        .template_args = &bare_first,
        .system_prompt = "Owned fictional nested prompts.",
        .no_default_append_system_prompt = true,
    };
    var table = plain.vtable.*;
    table.dirOpenFile = Probe.openFile;
    table.dirOpenDir = Probe.openDir;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    defer Probe.reset(false);

    // Each first spelling reads its regular file once, a different directory
    // with the same filename still reads, and .md directories retain the
    // two existing spelling groups rather than sharing the new FILE key.
    for ([_][]const []const u8{ &bare_first, &dotted_first, &doubled_first }) |order| {
        var order_opts = opts;
        order_opts.template_args = order;
        try Fixture.bodies(tmp.dir, "first fictional nested body");
        Probe.reset(true);
        try t.expectError(error.AccessDenied, Snapshot.load(gpa, io, cwd, null, order_opts));
        try t.expectEqualSlices(usize, &.{ 1, 0, 0, 0 }, &Probe.opens);

        Probe.reset(false);
        var current = try Snapshot.load(gpa, io, cwd, null, order_opts);
        defer current.deinit();
        try t.expectEqualSlices(usize, &.{ 2, 2, 1, 2 }, &Probe.opens);
        try Fixture.expectBodies(a, &current, "first fictional nested body", sub_file);

        var owned_system: ?[]u8 = try current.systemPrompt(gpa, null);
        defer if (owned_system) |bytes| gpa.free(bytes);
        var owned_context: ?[]u8 = null;
        defer if (owned_context) |bytes| gpa.free(bytes);
        var cfg = @import("../agent/loop.zig").AgentConfig{ .system_prompt = owned_system.?, .context_prompt = current.context_prompt };
        var model: ?[]const u8 = null;
        var model_owned = false;
        var live: live_state.LiveState = .{
            .gpa = gpa,
            .io = io,
            .cwd = cwd,
            .agent_dir = null,
            .snapshot = &current,
            .agent_cfg = &cfg,
            .owned_system = &owned_system,
            .owned_context = &owned_context,
            .model_display = &model,
            .model_display_owned = &model_owned,
        };

        try Fixture.bodies(tmp.dir, "\xff");
        Probe.reset(false);
        try t.expectError(error.InvalidMarkdown, live_state.applyReload(&live));
        try t.expectEqualSlices(usize, &.{ 1, 0, 0, 0 }, &Probe.opens);
        try Fixture.expectBodies(a, &current, "first fictional nested body", sub_file);

        try Fixture.bodies(tmp.dir, "fresh fictional nested body");
        Probe.reset(false);
        const summary = try live_state.applyReload(&live);
        defer gpa.free(summary);
        try t.expectEqualStrings("Reloaded: 0 context file(s), 0 skill(s), 3 template(s)", summary);
        try t.expectEqualSlices(usize, &.{ 2, 2, 1, 2 }, &Probe.opens);
        try Fixture.expectBodies(a, &current, "fresh fictional nested body", sub_file);
    }

    // Reverse the distinct-file winner. The third-dot alias remains a
    // separately read input even after the other two spellings succeed.
    const distinct = [_][]const u8{
        "././other/m04-nested-shared.md", "other/m04-nested-shared.md", "./other/m04-nested-shared.md",
        "sub/m04-nested-shared.md",       "./sub/m04-nested-shared.md", "././sub/m04-nested-shared.md",
        "./././sub/m04-nested-shared.md", "./sub/m04-nested-folder.md", "sub/m04-nested-folder.md",
        "././sub/m04-nested-folder.md",   "sub/m04-nested-unique.md",   "m04-nested-shared",
    };
    var distinct_opts = opts;
    distinct_opts.template_args = &distinct;
    Probe.reset(false);
    var separate = try Snapshot.load(gpa, io, cwd, null, distinct_opts);
    defer separate.deinit();
    try t.expectEqualSlices(usize, &.{ 3, 2, 1, 2 }, &Probe.opens);
    try Fixture.expectBodies(a, &separate, "other fictional shared body", other_file);

    try tmp.dir.writeFile(plain, .{ .sub_path = "work/sub/m04-nested-shared.md", .data = "---\nname: m04-nested-skill\ndescription: Fictional skill\n---\nFictional nested skill body" });
    var skill_opts = opts;
    skill_opts.template_args = &.{};
    skill_opts.skill_args = &.{ "sub/m04-nested-shared.md", "./sub/m04-nested-shared.md", "././sub/m04-nested-shared.md" };
    Probe.reset(false);
    var skill_snapshot = try Snapshot.load(gpa, io, cwd, null, skill_opts);
    defer skill_snapshot.deinit();
    try t.expectEqualSlices(usize, &.{ 3, 0, 0, 0 }, &Probe.opens);
    try t.expectEqual(@as(usize, 1), skill_snapshot.found.len);
    try t.expectEqualStrings("m04-nested-skill", skill_snapshot.found[0].name);
}

test "snapshot resolves explicit path while automatic discovery is disabled" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "hello.md", .data = "---\ndescription: greeting\n---\nHi $1 and {{model}}" });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = buf[0..try tmp.dir.realPath(io, &buf)];
    var snap = try Snapshot.load(gpa, io, cwd, null, .{ .no_skills = true, .no_prompt_templates = true, .template_args = &.{"hello.md"} });
    defer snap.deinit();
    const msg = (try snap.expand(gpa, "/hello 'test one'", "model", "mock")).?;
    defer gpa.free(msg);
    try std.testing.expectEqualStrings("Hi test one and model", msg);
    const spaced = (try snap.expand(gpa, "/hello\u{3000}'café \u{202f}here'\u{a0}skip", "model", "mock")).?;
    defer gpa.free(spaced);
    try std.testing.expectEqualStrings("Hi café \u{202f}here and model", spaced);
    try std.testing.expectEqualStrings("greeting", snap.commands[0].description);
    try std.testing.expectEqualStrings("temporary", snap.commands[0].sourceInfo.scope);
}

test "trusted portable-dot project denial skips registered Markdown member probes" {
    const t = std.testing;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bundle = "owned-alias-probe-bundle";
    const registry_name = "owned-alias-probe-fixture";
    const live_skill = "skills/alias-live-skill.md";
    const denied_skill = "skills/alias-denied-skill.md";
    const live_prompt = "prompts/alias-live-prompt.md";
    const denied_prompt = "prompts/alias-denied-prompt.md";
    const settings_path = "work/.pi/settings.json";
    const Policy = struct {
        source: []const u8,
        skills: []const []const u8,
        prompts: []const []const u8,
        autoload: ?bool = null,
    };
    const Fixture = struct {
        fn policy(alloc: Allocator, dir: Io.Dir, path: []const u8, policy_row: Policy) !void {
            const json = try std.json.Stringify.valueAlloc(alloc, .{ .packages = [_]Policy{policy_row} }, .{ .emit_null_optional_fields = false });
            try dir.writeFile(t.io, .{ .sub_path = path, .data = json });
        }

        fn expectCommands(snap: *const Snapshot, all_members: bool) !void {
            try t.expectEqual(@as(usize, if (all_members) 4 else 2), snap.commands.len);
            for ([_][]const u8{ "skill:alias-live-skill", "alias-live-prompt", "skill:alias-denied-skill", "alias-denied-prompt" }, 0..) |name, index| {
                var matches: usize = 0;
                for (snap.commands) |command| {
                    if (!eq(command.name, name)) continue;
                    matches += 1;
                    try t.expectEqualStrings("user", command.sourceInfo.scope);
                    try t.expectEqualStrings("package", command.sourceInfo.origin);
                }
                try t.expectEqual(@as(usize, if (index < 2 or all_members) 1 else 0), matches);
            }
        }
    };

    const Probe = struct {
        const Mark = enum { package_root, manifest_file, kept_skill, blocked_skill, kept_prompt, blocked_prompt };
        const Phase = enum { observe, deny_members, no_package };
        const Counts = [6]usize;
        const zero: Counts = .{ 0, 0, 0, 0, 0, 0 };
        threadlocal var phase: Phase = .observe;
        threadlocal var owned: [6][]const u8 = .{ "", "", "", "", "", "" };
        threadlocal var stats: Counts = zero;
        threadlocal var files: Counts = zero;
        threadlocal var dirs: Counts = zero;
        threadlocal var unbound: usize = 0;

        fn begin(next: Phase) void {
            phase = next;
            stats = zero;
            files = zero;
            dirs = zero;
            unbound = 0;
        }

        fn refuse(path: []const u8, counts: *Counts) bool {
            const leaf = std.fs.path.basename(path);
            for (owned, 0..) |expected, i| {
                if (expected.len == 0 or !eq(leaf, std.fs.path.basename(expected))) continue;
                if (!eq(path, expected)) {
                    unbound += 1;
                    return true;
                }
                counts[i] += 1;
                const mark: Mark = @enumFromInt(i);
                return phase == .no_package or (phase == .deny_members and (mark == .blocked_skill or mark == .blocked_prompt));
            }
            return false;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (refuse(path, &stats)) return error.AccessDenied;
            return t.io.vtable.dirStatFile(userdata, dir, path, opts);
        }

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (refuse(path, &files)) return error.AccessDenied;
            return t.io.vtable.dirOpenFile(userdata, dir, path, opts);
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (refuse(path, &dirs)) return error.AccessDenied;
            return t.io.vtable.dirOpenDir(userdata, dir, path, opts);
        }

        fn expectFile(mark: Mark, present: bool) !void {
            const i = @intFromEnum(mark);
            if (present) {
                try t.expect(stats[i] != 0 and files[i] != 0);
            } else {
                try t.expect(stats[i] == 0 and files[i] == 0 and dirs[i] == 0);
            }
        }
    };

    try tmp.dir.createDirPath(plain, "work/.pi");
    try tmp.dir.createDirPath(plain, "profile");
    try tmp.dir.createDirPath(plain, bundle ++ "/skills");
    try tmp.dir.createDirPath(plain, bundle ++ "/prompts");
    try tmp.dir.writeFile(plain, .{ .sub_path = bundle ++ "/" ++ live_skill, .data = "---\nname: alias-live-skill\n---\nOwned live skill." });
    try tmp.dir.writeFile(plain, .{ .sub_path = bundle ++ "/" ++ denied_skill, .data = "---\nname: alias-denied-skill\n---\nOwned otherwise admitted skill." });
    try tmp.dir.writeFile(plain, .{ .sub_path = bundle ++ "/" ++ live_prompt, .data = "Owned live prompt." });
    try tmp.dir.writeFile(plain, .{ .sub_path = bundle ++ "/" ++ denied_prompt, .data = "Owned otherwise admitted prompt." });
    const manifest_json = try std.json.Stringify.valueAlloc(a, .{
        .name = registry_name,
        .pi = .{ .skills = [_][]const u8{ live_skill, denied_skill }, .prompts = [_][]const u8{ live_prompt, denied_prompt } },
    }, .{});
    try tmp.dir.writeFile(plain, .{ .sub_path = bundle ++ "/package.json", .data = manifest_json });
    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const root = try tmp.dir.realPathFileAlloc(plain, bundle, a);
    const identity = try std.fmt.allocPrint(a, "path:{s}", .{root});
    const row = packages.Package{ .name = registry_name, .path = root };
    const registry_json = try std.json.Stringify.valueAlloc(a, [_]packages.Package{row}, .{ .emit_null_optional_fields = false });
    try tmp.dir.writeFile(plain, .{ .sub_path = "profile/packages.json", .data = registry_json });
    try Fixture.policy(a, tmp.dir, "profile/settings.json", .{
        .source = identity,
        .skills = &.{ live_skill, denied_skill },
        .prompts = &.{ live_prompt, denied_prompt },
    });

    Probe.owned = .{
        root,
        try std.fs.path.join(a, &.{ root, "package.json" }),
        try std.fs.path.join(a, &.{ root, "skills", "alias-live-skill.md" }),
        try std.fs.path.join(a, &.{ root, "skills", "alias-denied-skill.md" }),
        try std.fs.path.join(a, &.{ root, "prompts", "alias-live-prompt.md" }),
        try std.fs.path.join(a, &.{ root, "prompts", "alias-denied-prompt.md" }),
    };
    defer {
        Probe.owned = .{ "", "", "", "", "", "" };
        Probe.begin(.observe);
    }
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.open;
    table.dirOpenDir = Probe.openDir;
    const observed: Io = .{ .userdata = plain.userdata, .vtable = &table };
    const observed_options: Options = .{
        .trusted = true,
        .project_package_member_filters = true,
        .no_context_files = true,
        .no_default_append_system_prompt = true,
        .system_prompt = "Fixed fictional system",
    };
    const variants = [_]struct { skills: []const []const u8, prompts: []const []const u8, phase: Probe.Phase }{
        .{ .skills = &.{}, .prompts = &.{}, .phase = .observe },
        .{ .skills = &.{"-" ++ denied_skill}, .prompts = &.{"-" ++ denied_prompt}, .phase = .deny_members },
        .{ .skills = &.{"-./" ++ denied_skill}, .prompts = &.{"-./" ++ denied_prompt}, .phase = .deny_members },
    };
    for (variants) |variant| {
        try Fixture.policy(a, tmp.dir, settings_path, .{
            .source = identity,
            .skills = variant.skills,
            .prompts = variant.prompts,
            .autoload = false,
        });
        Probe.begin(variant.phase);
        var snapshot = try Snapshot.load(t.allocator, observed, cwd, profile, observed_options);
        defer snapshot.deinit();
        const all_members = variant.phase == .observe;
        try Fixture.expectCommands(&snapshot, all_members);
        // A live sibling still needs the admitted root and its manifest.
        try t.expect(Probe.stats[@intFromEnum(Probe.Mark.package_root)] != 0);
        try Probe.expectFile(.manifest_file, true);
        try Probe.expectFile(.kept_skill, true);
        try Probe.expectFile(.kept_prompt, true);
        try Probe.expectFile(.blocked_skill, all_members);
        try Probe.expectFile(.blocked_prompt, all_members);
        try t.expectEqual(@as(usize, 0), Probe.unbound);
    }

    // The duplicate is refused before the existing package load, not just decode.
    try Fixture.policy(a, tmp.dir, settings_path, .{
        .source = identity,
        .skills = &.{},
        .prompts = &.{ "-" ++ denied_prompt, "-./" ++ denied_prompt },
        .autoload = false,
    });
    Probe.begin(.no_package);
    try t.expectError(error.DuplicatePackagePromptPath, Snapshot.load(t.allocator, observed, cwd, profile, observed_options));
    try t.expectEqual(Probe.zero, Probe.stats);
    try t.expectEqual(Probe.zero, Probe.files);
    try t.expectEqual(Probe.zero, Probe.dirs);
    try t.expectEqual(@as(usize, 0), Probe.unbound);
}
