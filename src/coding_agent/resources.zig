//! One immutable snapshot for the CLI, REPL and RPC. Rebuild *before* swapping
//! on /reload: a malformed file must not discard the last working configuration.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const context = @import("context.zig");
const markdown = @import("markdown.zig");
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
    skill_args: []const []const u8 = &.{},
    template_args: []const []const u8 = &.{},
    system_prompt: ?[]const u8 = null,
    append_system: []const []const u8 = &.{},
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
pub const max_commands = 512;
pub const builtins = [_][]const u8{ "help", "mcp", "theme", "paste", "send", "cancel", "attach", "follow-up", "cycle-model", "models", "scoped-models", "?", "quit", "exit", "session", "new", "name", "model", "context", "compact", "export", "export-jsonl", "backup", "import", "import-copy", "fork", "clone", "tree", "tree-preview", "tree-summary", "label", "labels", "reload", "hotkeys", "tool-output", "changelog", "copy", "login", "logout", "settings", "trust", "resume", "commands", "thinking" };
fn reserved(name: []const u8) bool {
    for (builtins) |builtin| if (eq(name, builtin)) return true;
    // Never reinterpret upstream-only local actions as provider prompts.
    if (eq(name, "share") or eq(name, "bug")) return true;
    return std.mem.startsWith(u8, name, "skill:");
}

const Inventory = struct {
    a: Allocator,
    io: Io,
    opts: Options,
    commands: std.ArrayList(Command) = .empty,
    templates: std.ArrayList(prompts.PromptTemplate) = .empty,
    found: std.ArrayList(skills.Skill) = .empty,
    package_filter: ?packages.Package = null,

    fn add(self: *Inventory, item: anytype, scope: []const u8, pkg: ?[]const u8) !void {
        const is_skill = @TypeOf(item) == skills.Skill;
        if (pkg != null) {
            if (self.package_filter) |filter| {
                if (!filter.includesFile(if (is_skill) .skills else .prompts, item.path)) return;
            }
        }
        if (!is_skill and (reserved(item.name) or item.name.len == 0 or prompts.nameLength(item.name) != item.name.len)) return;
        if (is_skill and !eq(scope, "temporary")) {
            var has_filter = false;
            for (self.opts.skill_args) |arg| {
                if (pathArg(arg)) continue;
                has_filter = true;
                if (eq(arg, item.name)) break;
            } else if (has_filter) return;
        }
        const name = if (is_skill) try std.mem.concat(self.a, u8, &.{ "skill:", item.name }) else item.name;
        for (self.commands.items) |other| if (eq(name, other.name)) return;
        if (self.commands.items.len >= max_commands) return error.TooManyResources;
        const doc = markdown.parse(item.content);
        try self.commands.append(self.a, .{
            .name = name,
            .description = if (is_skill and !doc.has_description) "" else try doc.describe(self.a, 4096),
            .argumentHint = if (doc.argument_hint) |hint| if (hint.len <= 512) hint else null else null,
            .source = if (is_skill) "skill" else "prompt",
            .sourceInfo = .{ .path = item.path, .source = pkg orelse if (eq(scope, "temporary")) "cli" else "local", .scope = scope, .origin = if (pkg != null) "package" else "top-level", .baseDir = std.fs.path.dirname(item.path) },
        });
        if (is_skill) try self.found.append(self.a, item) else try self.templates.append(self.a, item);
    }

    fn scan(self: *Inventory, dir: []const u8, scope: []const u8, pkg: ?[]const u8, comptime skill: bool) !void {
        if (skill) {
            var entries: std.ArrayList(skills.Skill) = .empty;
            try skills.scanSkillsDir(self.a, self.io, dir, &entries);
            for (entries.items) |item| try self.add(item, scope, pkg);
        } else {
            var entries: std.ArrayList(prompts.PromptTemplate) = .empty;
            try prompts.scanDir(self.a, self.io, dir, &entries);
            std.mem.sort(prompts.PromptTemplate, entries.items, {}, struct {
                fn lt(_: void, a: prompts.PromptTemplate, b: prompts.PromptTemplate) bool {
                    return std.mem.lessThan(u8, a.name, b.name);
                }
            }.lt);
            for (entries.items) |item| try self.add(item, scope, pkg);
        }
    }
    fn scanBase(self: *Inventory, base: []const u8, scope: []const u8, pkg: ?[]const u8) !void {
        if (!self.opts.no_skills) try self.scan(try std.fs.path.join(self.a, &.{ base, "skills" }), scope, pkg, true);
        if (!self.opts.no_prompt_templates) try self.scan(try std.fs.path.join(self.a, &.{ base, "prompts" }), scope, pkg, false);
    }
    fn loadPackages(self: *Inventory, dir: []const u8, scope: []const u8) !void {
        if (self.opts.no_skills and self.opts.no_prompt_templates) return;
        const registered = try packages.list(self.a, self.io, dir);
        if (registered.len == 0) return;
        const policy: package_selection.Policy = if (eq(scope, "user"))
            try package_selection.loadProfile(self.a, self.io, dir)
        else
            .unchanged;
        defer policy.deinit(self.a);
        for (registered) |pkg| {
            if (!policy.allowsRegistered(pkg.path)) continue;
            const load_skills = !self.opts.no_skills and pkg.loads(.skills);
            const load_prompts = !self.opts.no_prompt_templates and pkg.loads(.prompts);
            if (!load_skills and !load_prompts) continue;
            const info = try packages.manifestFor(self.a, self.io, pkg.path, load_skills, load_prompts);
            if (!eq(pkg.name, info.name)) return error.PackageNameChanged;
            self.package_filter = pkg;
            defer self.package_filter = null;
            if (load_skills) for (info.skills) |skill| {
                if (skill.file) {
                    if (pkg.includesFile(.skills, skill.path)) try self.add(try skills.loadFile(self.a, self.io, skill.path), scope, pkg.name);
                } else try self.scan(skill.path, scope, pkg.name, true);
            };
            if (load_prompts) for (info.prompts) |template| {
                if (template.file) {
                    if (pkg.includesFile(.prompts, template.path)) try self.add(try prompts.loadFile(self.a, self.io, template.path), scope, pkg.name);
                } else try self.scan(template.path, scope, pkg.name, false);
            };
        }
    }

    fn explicit(self: *Inventory, cwd: []const u8, comptime skill: bool) !void {
        for (if (skill) self.opts.skill_args else self.opts.template_args) |arg| {
            if (!pathArg(arg)) continue;
            const path = try std.fs.path.resolve(self.a, &.{ cwd, arg });
            if (std.mem.endsWith(u8, path, ".md")) {
                const item = if (skill) try skills.loadFile(self.a, self.io, path) else try prompts.loadFile(self.a, self.io, path);
                try self.add(item, "temporary", null);
            } else {
                const before = self.commands.items.len;
                try self.scan(path, "temporary", null, skill);
                if (self.commands.items.len == before) return error.NoResourcesAtPath;
            }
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

    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn load(gpa: Allocator, io: Io, cwd: []const u8, agent_dir: ?[]const u8, opts: Options) !Snapshot {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const bundle = try context.discoverOptions(a, io, cwd, agent_dir, opts.trusted, !opts.no_context_files);
        var inv = Inventory{ .a = a, .io = io, .opts = opts };
        // Explicit paths work even with automatic discovery disabled.
        try inv.explicit(cwd, true);
        try inv.explicit(cwd, false);
        if (opts.trusted) {
            const project = try std.fs.path.join(a, &.{ cwd, ".pi" });
            try inv.scanBase(project, "project", null);
            if (!opts.no_skills) for (try skills.loadConfigured(a, io, project)) |item| try inv.add(item, "project", null);
            if (!opts.no_prompt_templates) for (try prompts.loadConfigured(a, io, project)) |item| try inv.add(item, "project", null);
            try inv.loadPackages(project, "project");
            if (!opts.no_skills) try inv.scan(try std.fs.path.join(a, &.{ cwd, ".agents", "skills" }), "project", null, true);
        }
        if (agent_dir) |dir| {
            try inv.scanBase(dir, "user", null);
            if (!opts.no_skills) for (try skills.loadConfigured(a, io, dir)) |item| try inv.add(item, "user", null);
            if (!opts.no_prompt_templates) for (try prompts.loadConfigured(a, io, dir)) |item| try inv.add(item, "user", null);
            try inv.loadPackages(dir, "user");
        }
        for (opts.skill_args) |arg| {
            if (pathArg(arg)) continue;
            for (inv.found.items) |skill| {
                if (eq(arg, skill.name)) break;
            } else return error.UnknownSkill;
        }
        const ctx = try context.assembleContextPrompt(a, bundle.files);
        // Keep file inputs in the resource snapshot so a failed reload leaves
        // the previously verified prompt intact.
        const override = if (opts.system_prompt) |text| try context.promptInput(a, io, cwd, text) else bundle.system_override;
        if (opts.append_system.len > 128) return error.TooManyPromptInputs;
        const extra = try a.alloc([]const u8, opts.append_system.len);
        var size: usize = if (override) |text| text.len else 0;
        for (opts.append_system, extra) |text, *append| {
            append.* = try context.promptInput(a, io, cwd, text);
            size += append.*.len;
            if (size > 4 * 1024 * 1024) return error.SystemPromptTooLarge;
        }
        const base = try system.assemble(a, .{
            .system_override = override,
            .append_system = bundle.append_system,
            .extra_appends = extra,
            .skills_summary = if (opts.skill_reader) |reader| try skills.summarizeFor(a, inv.found.items, reader) else "",
        });
        return .{ .arena = arena, .opts = opts, .cwd = cwd, .agent_dir = agent_dir, .commands = inv.commands.items, .templates = inv.templates.items, .found = inv.found.items, .context_count = bundle.files.len, .context_prompt = ctx, .base = base };
    }

    pub fn systemPrompt(self: *const Snapshot, gpa: Allocator, thinking: ?[]const u8) ![]u8 {
        const level = try thinkingLevel(thinking orelse "off");
        return system.assemble(gpa, .{ .base_prompt = self.base, .thinking_level = if (eq(level, "off")) null else level });
    }

    pub fn initialTemplate(self: *const Snapshot, gpa: Allocator, arg: []const u8, model: []const u8, provider: []const u8) !?[]u8 {
        if (pathArg(arg)) return null;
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
