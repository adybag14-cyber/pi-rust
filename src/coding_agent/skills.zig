//! Discover SKILL.md under skills directories.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const markdown = @import("markdown.zig");
const configured = @import("configured_files.zig");
const MemberGate = configured.MemberGate;

pub const Skill = struct {
    name: []const u8,
    path: []const u8,
    content: []const u8,
    explicit_only: bool = false,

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
    return (try loadMarkdown(gpa, io, path, false)) orelse unreachable;
}

/// The caller already holds and has admitted this directory.
pub fn loadOrdinaryChild(gpa: Allocator, io: Io, directory: Io.Dir, path: []const u8) !Skill {
    const content = (try @import("configured_files.zig").readOrdinaryChild(gpa, io, directory, std.fs.path.basename(path), 512 * 1024, false)).?;
    return (try takeMarkdown(gpa, path, content, false)) orelse unreachable;
}

fn loadMarkdown(gpa: Allocator, io: Io, path: []const u8, flat: bool) !?Skill {
    if (!std.unicode.utf8ValidateSlice(path)) return error.InvalidSkillPath;
    if (!std.mem.endsWith(u8, path, ".md")) return error.ExpectedMarkdown;
    const content = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(512 * 1024));
    return takeMarkdown(gpa, path, content, flat);
}

fn scannedMarkdown(gpa: Allocator, io: Io, dir: Io.Dir, path: []const u8, flat: bool) !?Skill {
    if (!std.unicode.utf8ValidateSlice(path)) return error.InvalidSkillPath;
    const content = (@import("configured_files.zig").readOrdinaryChild(gpa, io, dir, std.fs.path.basename(path), 512 * 1024, true) catch |err| switch (err) {
        error.ExpectedOrdinaryResourceLeaf => return null,
        else => return err,
    }) orelse return null;
    return takeMarkdown(gpa, path, content, flat);
}

fn takeMarkdown(gpa: Allocator, path: []const u8, content: []u8, flat: bool) !?Skill {
    errdefer gpa.free(content);
    const name = (try markdownSkillName(path, content, flat)) orelse {
        gpa.free(content);
        return null;
    };
    const owned = try gpa.dupe(u8, name);
    errdefer gpa.free(owned);
    return .{ .name = owned, .path = try gpa.dupe(u8, path), .content = content };
}

fn markdownSkillName(path: []const u8, content: []const u8, flat: bool) !?[]const u8 {
    if (!std.unicode.utf8ValidateSlice(content)) return error.InvalidSkillEncoding;
    const doc = markdown.parse(content);
    // An arbitrary README in a scanned skills directory is not a skill.
    if (flat and !doc.has_description) return null;
    const parent = std.fs.path.dirname(path) orelse ".";
    const name = doc.name orelse if (std.mem.eql(u8, std.fs.path.basename(path), "SKILL.md")) std.fs.path.basename(parent) else std.fs.path.stem(path);
    if (name.len == 0 or name.len > 128 or std.mem.indexOfAny(u8, name, " \t\r\n/\\:") != null) return error.InvalidSkillName;
    for (name) |c| if (c < 0x20 or c == 0x7f or c == '"' or c == '<' or c == '>') return error.InvalidSkillName;
    return name;
}

/// Skills in the scope's exact settings list are commands for the user,
/// not automatically advertised resources for a model.
pub fn loadConfigured(gpa: Allocator, io: Io, base: []const u8) ![]Skill {
    return takeConfiguredFiles(gpa, try configured.load(gpa, io, base, .skill, std.math.maxInt(usize)));
}

pub fn loadConfiguredFromSettings(gpa: Allocator, scope: *const configured.ScopeSettings) ![]Skill {
    return takeConfiguredFiles(gpa, try scope.files(gpa, .skill, std.math.maxInt(usize)));
}

fn takeConfiguredFiles(gpa: Allocator, files: []configured.File) ![]Skill {
    errdefer configured.deinit(gpa, files);
    const out = try gpa.alloc(Skill, files.len);
    var count: usize = 0;
    errdefer {
        for (out[0..count]) |item| gpa.free(item.name);
        gpa.free(out);
    }
    for (files, out) |file, *item| {
        if (!std.unicode.utf8ValidateSlice(file.path)) return error.InvalidSkillPath;
        const name = (try markdownSkillName(file.path, file.bytes, false)) orelse return error.InvalidSkillName;
        item.* = .{ .name = try gpa.dupe(u8, name), .path = file.path, .content = file.bytes, .explicit_only = true };
        count += 1;
    }
    gpa.free(files);
    return out;
}

test "explicit configured skills are not advertised to the model" {
    const gpa = std.testing.allocator;
    const items = [_]Skill{
        .{ .name = "ordinary", .path = "ordinary.md", .content = "---\ndescription: visible-catalog-text\n---\nordinary-body" },
        .{ .name = "configured-only", .path = "configured-only.md", .content = "---\ndescription: manual-not-advertised\n---\nmanual-body", .explicit_only = true },
    };
    const summary = try summarizeFor(gpa, &items, .read);
    defer gpa.free(summary);
    try std.testing.expect(std.mem.indexOf(u8, summary, "visible-catalog-text") != null);
    try std.testing.expect(std.mem.indexOf(u8, summary, "configured-only") == null);
    try std.testing.expect(std.mem.indexOf(u8, summary, "manual-not-advertised") == null);
    try std.testing.expect(std.mem.indexOf(u8, summary, "manual-body") == null);
}

const SkillPattern = @import("../agent/path_glob.zig").SkillPattern;
const max_scanned_skills = 512;

// One bounded data-only rule stack per discovery root. Rules from a child
// directory never affect a sibling, even when the two share a basename.
const Scan = struct {
    arena: Allocator,
    rules: std.ArrayList(Rule) = .empty,
    files_left: usize = 16384,
    rule_bytes: usize = 256 * 1024,
    work: usize = 64 * 1024 * 1024,
    denied_slots: usize = 0,
    prepared_conventional: bool = false,

    const Rule = struct {
        skip: usize,
        pattern: SkillPattern,
        directory: bool,
        negate: bool,
    };

    fn load(self: *Scan, dir: Io.Dir, io: Io, base: []const u8) !void {
        const skip = std.mem.trimEnd(u8, base, std.fs.path.sep_str).len + 1;
        for ([_][]const u8{ ".gitignore", ".ignore", ".fdignore" }) |file| {
            const text = (@import("configured_files.zig").readOrdinaryChild(self.arena, io, dir, file, self.rule_bytes, false) catch |err| switch (err) {
                error.ConfiguredResourceMissing => continue,
                error.ConfiguredResourceNotOrdinaryFile, error.ConfiguredResourceTooLarge => return error.InvalidSkillIgnoreFile,
                else => return err,
            }) orelse unreachable;
            self.rule_bytes -= text.len;
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |raw| {
                var rule = std.mem.trimEnd(u8, raw, " \t\r");
                if (rule.len == 0 or rule[0] == '#') continue;
                const negate = rule[0] == '!';
                if (negate) rule = rule[1..];
                const anchored = std.mem.startsWith(u8, rule, "/");
                if (anchored) rule = rule[1..];
                const directory = std.mem.endsWith(u8, rule, "/");
                if (directory) rule = rule[0 .. rule.len - 1];
                if (std.mem.startsWith(u8, rule, "\\!") or std.mem.startsWith(u8, rule, "\\#")) rule = rule[1..];
                if (rule.len == 0) continue;
                if (self.rules.items.len >= 4096) return error.TooManySkillIgnoreRules;
                try self.rules.append(self.arena, .{ .skip = skip, .pattern = try SkillPattern.init(self.arena, rule, anchored), .directory = directory, .negate = negate });
            }
        }
    }

    fn admitLeaf(self: *Scan, loaded: usize, gate: ?MemberGate, path: []const u8) anyerror!bool {
        if (loaded >= max_scanned_skills - self.denied_slots) return error.TooManySkills;
        const filter = gate orelse return true;
        const policy = filter.conventional_skills orelse return true;
        if (!self.prepared_conventional) {
            try policy.prepareFn(policy.context);
            self.prepared_conventional = true;
        }
        if (try policy.allowsFn(policy.context, path)) return true;
        // A denied eligible name consumes a slot without a body probe.
        self.denied_slots += 1;
        return false;
    }

    fn ignored(self: *Scan, path: []const u8, dir: bool) !bool {
        var hidden = false;
        for (self.rules.items) |rule| {
            if (rule.directory and !dir) continue;
            if (rule.skip >= path.len) return error.InvalidSkillPath;
            if (try rule.pattern.matches(path[rule.skip..], &self.work)) hidden = !rule.negate;
        }
        return hidden;
    }
};

pub fn scanSkillsDir(gpa: Allocator, io: Io, dir_path: []const u8, out: *std.ArrayList(Skill)) !void {
    try scanFilteredDir(gpa, io, dir_path, out, null);
}

pub fn scanFilteredDir(gpa: Allocator, io: Io, dir_path: []const u8, out: *std.ArrayList(Skill), gate: ?MemberGate) !void {
    const dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.SymLinkLoop => return,
        else => return err,
    };
    defer dir.close(io);
    try scanOpenedFiltered(gpa, io, dir, dir_path, out, gate);
}

/// Use the same bounded discovery on a caller-admitted, already open directory.
pub fn scanOpenedDir(gpa: Allocator, io: Io, dir: Io.Dir, dir_path: []const u8, out: *std.ArrayList(Skill)) !void {
    try scanOpenedFiltered(gpa, io, dir, dir_path, out, null);
}

fn scanOpenedFiltered(gpa: Allocator, io: Io, dir: Io.Dir, dir_path: []const u8, out: *std.ArrayList(Skill), gate: ?MemberGate) !void {
    var storage = std.heap.ArenaAllocator.init(gpa);
    defer storage.deinit();
    var state = Scan{ .arena = storage.allocator() };
    try scan(gpa, io, dir, dir_path, out, 0, &state, gate);
}

const Child = struct {
    path: []const u8,
    dir: bool,
    fn less(_: void, a: Child, b: Child) bool {
        return std.mem.lessThan(u8, a.path, b.path);
    }
};

fn scan(gpa: Allocator, io: Io, dir: Io.Dir, dir_path: []const u8, out: *std.ArrayList(Skill), depth: usize, state: *Scan, gate: ?MemberGate) anyerror!void {
    const restore = state.rules.items.len;
    defer state.rules.shrinkRetainingCapacity(restore);
    try state.load(dir, io, dir_path);
    var it = dir.iterate();
    // A visible SKILL.md terminates discovery: its examples and nested
    // directories are not separate skills. Flat files are root-only.
    var children: std.ArrayList(Child) = .empty;
    while (try it.next(io)) |entry| {
        if (state.files_left == 0) return error.SkillDirectoryTooLarge;
        state.files_left -= 1;
        if (entry.name[0] == '.' or std.mem.eql(u8, entry.name, "node_modules")) continue;
        const main = std.mem.eql(u8, entry.name, "SKILL.md");
        const is_dir = entry.kind == .directory;
        if (!is_dir and !(entry.kind == .file and (main or (depth == 0 and std.mem.endsWith(u8, entry.name, ".md"))))) continue;
        const path = try std.fs.path.join(state.arena, &.{ dir_path, entry.name });
        if (try state.ignored(path, is_dir)) continue;
        if (!is_dir and main) {
            // An excluded ordinary entry still owns this skill directory.
            // Do not open it or reinterpret nested examples as new skills.
            if (gate) |filter| if (!filter.allows(path)) return;
            if (!try state.admitLeaf(out.items.len, gate, path)) return;
            var skill = (try scannedMarkdown(gpa, io, dir, path, false)) orelse continue;
            errdefer skill.deinit(gpa);
            try out.append(gpa, skill);
            return;
        }
        try children.append(state.arena, .{ .path = path, .dir = is_dir });
    }
    std.mem.sort(Child, children.items, {}, Child.less);
    for (children.items) |child| {
        if (child.dir) {
            if (depth >= 12) continue;
            const next = dir.openDir(io, std.fs.path.basename(child.path), .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound, error.SymLinkLoop => continue,
                else => return err,
            };
            defer next.close(io);
            try scan(gpa, io, next, child.path, out, depth + 1, state, gate);
        } else {
            if (gate) |filter| if (!filter.allows(child.path)) continue;
            if (!try state.admitLeaf(out.items.len, gate, child.path)) continue;
            var skill = (try scannedMarkdown(gpa, io, dir, child.path, true)) orelse continue;
            errdefer skill.deinit(gpa);
            try out.append(gpa, skill);
        }
    }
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

pub const Reader = enum { read, bash };

/// Serialize one metadata field, not the skill's Markdown body. Keep even
/// unusual filenames on one line and unable to introduce a new XML node.
fn appendXml(out: *std.ArrayList(u8), a: Allocator, value: []const u8) !void {
    var start: usize = 0;
    for (value, 0..) |c, i| {
        const escaped: []const u8 = switch (c) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            '\'' => "&apos;",
            0...31, 127 => " ",
            else => continue,
        };
        try out.appendSlice(a, value[start..i]);
        try out.appendSlice(a, escaped);
        start = i + 1;
    }
    try out.appendSlice(a, value[start..]);
}

fn appendXmlDescription(out: *std.ArrayList(u8), a: Allocator, doc: markdown.Document) !void {
    const limit = 1024;
    if (doc.style == .plain and doc.description.len <= limit) {
        // The skill owns these bytes until the XML writer copies them.
        return appendXml(out, a, doc.description);
    }
    const description = try doc.describe(a, limit);
    defer a.free(description);
    return appendXml(out, a, description);
}

pub fn invocation(a: Allocator, skill: Skill, cwd: []const u8, args: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "<skill name=\"");
    try appendXml(&out, a, skill.name);
    try out.appendSlice(a, "\" location=\"");
    try appendXml(&out, a, skill.path);
    try out.appendSlice(a, "\">\nReferences are relative to ");
    try appendXml(&out, a, std.fs.path.dirname(skill.path) orelse cwd);
    try out.print(a, ".\n\n{s}\n</skill>\n\n{s}", .{ markdown.parse(skill.content).body, args });
    return out.toOwnedSlice(a);
}

pub fn summarize(gpa: Allocator, skills: []const Skill) ![]u8 {
    return summarizeFor(gpa, skills, .read);
}

pub fn summarizeFor(a: Allocator, skills: []const Skill, reader: Reader) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (skills) |skill| {
        if (skill.explicit_only) continue;
        const doc = markdown.parse(skill.content);
        if (doc.manual_only) continue;
        // Do not emit a banner or location for an explicitly blank description.
        if (doc.has_description and @import("../agent/command_space.zig").trim(doc.description).len == 0) continue;
        if (out.items.len == 0) {
            try out.print(a, "When a task matches a skill, use {s} to read its file. Resolve relative references from its directory.\n<available_skills>\n", .{@tagName(reader)});
        }
        try out.appendSlice(a, "  <skill>\n    <name>");
        try appendXml(&out, a, skill.name);
        try out.appendSlice(a, "</name>\n    <description>");
        // Legacy native skills may lack metadata. Never promote their
        // first body line to a system instruction.
        if (doc.has_description) try appendXmlDescription(&out, a, doc);
        try out.appendSlice(a, "</description>\n    <location>");
        try appendXml(&out, a, skill.path);
        try out.appendSlice(a, "</location>\n  </skill>\n");
    }
    if (out.items.len > 0) try out.appendSlice(a, "</available_skills>");
    return out.toOwnedSlice(a);
}

test "model skill summaries omit explicitly described whitespace-only rows" {
    const t = std.testing;
    const blank = [_]Skill{
        .{
            .name = "quoted-blank",
            .path = "fictional/quoted.md",
            .content = "---\ndescription: '\u{00a0} \u{2003} \u{3000}'\n---\nnot advertised",
        },
        .{
            .name = "folded-blank",
            .path = "fictional/folded.md",
            .content = "---\ndescription: >-\n  \u{00a0}\n  \u{2003} \u{3000}\n---\nnot advertised",
        },
        .{
            .name = "literal-blank",
            .path = "fictional/literal.md",
            .content = "---\ndescription: |\n  \u{3000}\n  \u{2003} \u{00a0}\n---\nnot advertised",
        },
    };
    for (blank) |skill| try t.expect(markdown.parse(skill.content).has_description);
    var refused = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    const limited = refused.allocator();
    const empty = try summarizeFor(limited, &blank, .read);
    defer limited.free(empty);
    try t.expectEqualStrings("", empty);
    try t.expect(!refused.has_induced_failure);
    try t.expectEqual(@as(usize, 0), refused.alloc_index);

    const mixed = blank ++ [_]Skill{
        .{ .name = "healthy", .path = "fictional/healthy.md", .content = "---\ndescription: Ready & safe\n---\nbody" },
        .{
            .name = "margin",
            .path = "fictional/margin.md",
            .content = "---\ndescription: ' \u{00a0}Keep <margin>\u{3000} '\n---\nbody",
        },
        .{ .name = "legacy", .path = "fictional/legacy.md", .content = "This body does not become a description." },
        .{
            .name = "manual",
            .path = "fictional/manual.md",
            .content = "---\ndescription: Manual use\ndisable-model-invocation: true\n---\nbody",
        },
        .{
            .name = "explicit",
            .path = "fictional/explicit.md",
            .content = "---\ndescription: Explicit use\n---\nbody",
            .explicit_only = true,
        },
    };
    const summary = try summarizeFor(t.allocator, &mixed, .read);
    defer t.allocator.free(summary);
    const expected = "When a task matches a skill, use read to read its file. Resolve relative references from its directory.\n" ++
        "<available_skills>\n" ++
        "  <skill>\n    <name>healthy</name>\n    <description>Ready &amp; safe</description>\n    <location>fictional/healthy.md</location>\n  </skill>\n" ++
        "  <skill>\n    <name>margin</name>\n    <description> \u{00a0}Keep &lt;margin&gt;\u{3000} </description>\n    <location>fictional/margin.md</location>\n  </skill>\n" ++
        "  <skill>\n    <name>legacy</name>\n    <description></description>\n    <location>fictional/legacy.md</location>\n  </skill>\n" ++
        "</available_skills>";
    try t.expectEqualStrings(expected, summary);
}

test "skill summaries escape borrowed plain descriptions without allocating a copy" {
    const t = std.testing;
    const plain = markdown.parse("---\ndescription: 'A < B & C > D \"quoted\"'\n---\nfictional body");
    const escaped = "A &lt; B &amp; C &gt; D &quot;quoted&quot;";
    var backing: [escaped.len]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&backing);
    const limited = fixed.allocator();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(limited);
    try out.ensureTotalCapacityPrecise(limited, escaped.len);
    try t.expectError(error.OutOfMemory, limited.alloc(u8, 1));
    try appendXmlDescription(&out, limited, plain);
    try t.expectEqualStrings(escaped, out.items);

    const clipped = [_]u8{'x'} ** 1023;
    const cases = [_]struct { source: []const u8, expected: []const u8 }{
        .{
            .source = "---\ndescription: " ++ clipped ++ "\xc3\xa9tail\n---\nowned body",
            .expected = &clipped,
        },
        .{
            .source = "---\ndescription: >\n  folded &\n  next <\n---\nowned body",
            .expected = "folded &amp; next &lt;",
        },
        .{
            .source = "---\ndescription: |\n  literal &\n    indented >\n---\nowned body",
            .expected = "literal &amp;   indented &gt;",
        },
    };
    for (cases) |item| {
        var xml: std.ArrayList(u8) = .empty;
        defer xml.deinit(t.allocator);
        try appendXmlDescription(&xml, t.allocator, markdown.parse(item.source));
        try t.expectEqualStrings(item.expected, xml.items);
    }

    const summary = try summarize(t.allocator, &.{.{
        .name = "legacy",
        .path = "owned/legacy/SKILL.md",
        .content = "# Fictional legacy body marker\n",
    }});
    defer t.allocator.free(summary);
    try t.expect(std.mem.indexOf(u8, summary, "<description></description>") != null);
    try t.expect(std.mem.indexOf(u8, summary, "legacy body marker") == null);
}

test "conventional skill exclusions consume the existing cap in either order" {
    const t = std.testing;
    const GateProbe = struct {
        prepared: usize = 0,
        seen: usize = 0,

        fn prepare(context_arg: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context_arg));
            self.prepared += 1;
            if (self.prepared != 1) return error.TestUnexpectedResult;
        }

        fn allows(context_arg: *anyopaque, path: []const u8) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(context_arg));
            if (self.prepared != 1) return error.TestUnexpectedResult;
            self.seen += 1;
            return !std.mem.eql(u8, path, "fixture/denied/SKILL.md");
        }

        fn prior(_: *const anyopaque, _: []const u8) bool {
            return true;
        }
    };
    const kept = "fixture/kept/SKILL.md";
    const denied = "fixture/denied/SKILL.md";
    const orders = [_][2][]const u8{ .{ denied, kept }, .{ kept, denied } };
    for (orders, 0..) |order, index| {
        for (510..512) |initial| {
            var state: Scan = .{ .arena = t.allocator };
            var probe: GateProbe = .{};
            const gate: MemberGate = .{
                .context = &probe,
                .allowsFn = GateProbe.prior,
                .conventional_skills = .{ .context = &probe, .prepareFn = GateProbe.prepare, .allowsFn = GateProbe.allows },
            };
            var loaded = initial;
            var simulated_reads: usize = 0;
            for (order) |path| {
                const keep = state.admitLeaf(loaded, gate, path) catch |err| {
                    if (err != error.TooManySkills) return err;
                    try t.expectEqual(@as(usize, 511), initial);
                    break;
                };
                if (keep) {
                    try t.expectEqualStrings(kept, path);
                    loaded += 1;
                    simulated_reads += 1;
                }
            } else try t.expectEqual(@as(usize, 510), initial);
            try t.expectEqual(@as(usize, 1), probe.prepared);
            try t.expectEqual(@as(usize, if (initial == 510) 2 else 1), probe.seen);
            try t.expectEqual(@as(usize, if (initial == 511 and index == 0) 0 else 1), simulated_reads);
            try t.expectEqual(@as(usize, if (initial == 511 and index == 1) 0 else 1), state.denied_slots);
            try t.expectEqual(@as(usize, max_scanned_skills), loaded + state.denied_slots);
        }
    }

    var ordinary: Scan = .{ .arena = t.allocator };
    try t.expect(try ordinary.admitLeaf(511, null, kept));
    try t.expectError(error.TooManySkills, ordinary.admitLeaf(512, null, kept));
    try t.expectEqual(@as(usize, 0), ordinary.denied_slots);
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
