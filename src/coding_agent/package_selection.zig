//! A profile package selection only intersects a previously approved local
//! registry. A settings path is never opened, installed or executed here.
const std = @import("std");
const builtin = @import("builtin");
const grammar = @import("configured_files.zig");
const packages = @import("packages.zig");
const Allocator = std.mem.Allocator;

pub const max_sources = 32;
pub const max_settings_bytes = 1024 * 1024;

const FilteredSource = struct {
    path: []const u8,
    members: ?[]const []const u8,
    prompt_members: ?[]const []const u8 = null,
    skill_members: ?[]const []const u8 = null,
    exact_registry_path: bool = false,

    fn matchesRegistered(self: FilteredSource, canonical: []const u8) bool {
        // Compare path: to the exact stored spelling. Never resolve the setting.
        return if (self.exact_registry_path) std.mem.eql(u8, self.path, canonical) else sameIdentity(self.path, canonical);
    }

    fn deinitMembers(self: FilteredSource, a: Allocator) void {
        if (self.members) |names| freeNames(a, names);
        if (self.prompt_members) |names| freeNames(a, names);
        if (self.skill_members) |names| freeNames(a, names);
    }

    fn cloneMembers(self: FilteredSource, a: Allocator, registered: []const u8) !FilteredSource {
        var owned = FilteredSource{
            .path = registered,
            .members = null,
            .exact_registry_path = self.exact_registry_path,
        };
        errdefer owned.deinitMembers(a);
        if (self.members) |names| owned.members = try copyNames(a, names);
        if (self.prompt_members) |names| owned.prompt_members = try copyNames(a, names);
        if (self.skill_members) |names| owned.skill_members = try copyNames(a, names);
        return owned;
    }
};

pub const Policy = union(enum) {
    unchanged,
    only: []const []const u8,
    only_with_members: []const FilteredSource,

    pub fn deinit(self: Policy, a: Allocator) void {
        switch (self) {
            .unchanged => {},
            .only => |paths| {
                for (paths) |path| a.free(path);
                a.free(paths);
            },
            .only_with_members => |entries| {
                for (entries) |entry| {
                    a.free(entry.path);
                    entry.deinitMembers(a);
                }
                a.free(entries);
            },
        }
    }

    pub fn allowsRegistered(self: Policy, canonical_registry_path: []const u8) bool {
        switch (self) {
            .unchanged => return true,
            .only => |paths| for (paths) |path| {
                if (sameIdentity(path, canonical_registry_path)) return true;
            },
            .only_with_members => |entries| for (entries) |entry| {
                if (entry.matchesRegistered(canonical_registry_path)) return true;
            },
        }
        return false;
    }

    fn filters(self: Policy, canonical_path: []const u8) ?FilteredSource {
        const entries = switch (self) {
            .only_with_members => |list| list,
            else => return null,
        };
        for (entries) |entry| if (entry.matchesRegistered(canonical_path)) return entry;
        return null;
    }
};

/// An arena-owned plan over registered rows only, in existing scope order.
pub const RegisteredPlan = struct {
    project: []const packages.Package = &.{},
    user: []const packages.Package = &.{},
    personal_filters: []const FilteredSource = &.{},

    fn personalFilter(self: RegisteredPlan, canonical_path: []const u8) ?FilteredSource {
        for (self.personal_filters) |entry| {
            if (entry.matchesRegistered(canonical_path)) return entry;
        }
        return null;
    }

    /// Profile filters narrow only retained personal registrations.
    pub fn personalPaletteMembers(self: RegisteredPlan, canonical_path: []const u8) ?[]const []const u8 {
        return if (self.personalFilter(canonical_path)) |entry| entry.members else null;
    }

    pub fn personalPromptMembers(self: RegisteredPlan, canonical_path: []const u8) ?[]const []const u8 {
        return if (self.personalFilter(canonical_path)) |entry| entry.prompt_members else null;
    }

    pub fn personalSkillMembers(self: RegisteredPlan, canonical_path: []const u8) ?[]const []const u8 {
        return if (self.personalFilter(canonical_path)) |entry| entry.skill_members else null;
    }
};

pub const RegisteredRows = struct {
    project: []const packages.Package = &.{},
    user: []const packages.Package = &.{},

    pub fn select(self: RegisteredRows, a: Allocator, policy: Policy) !RegisteredPlan {
        return selectRegistered(a, self.project, self.user, policy);
    }
};

/// Read only the existing registry rows. The optional project path is
/// supplied only after project trust; no package-root capability is acquired.
pub fn loadRegisteredRows(a: Allocator, io: std.Io, profile: ?[]const u8, trusted_project: ?[]const u8) !RegisteredRows {
    const project: []const packages.Package = if (trusted_project) |dir| try packages.list(a, io, dir) else &.{};
    const user: []const packages.Package = if (profile) |dir| try packages.list(a, io, dir) else &.{};
    return .{ .project = project, .user = user };
}

pub fn loadRegistered(a: Allocator, io: std.Io, profile: ?[]const u8, trusted_project: ?[]const u8) !RegisteredPlan {
    const rows = try loadRegisteredRows(a, io, profile, trusted_project);
    const policy: Policy = if (rows.user.len == 0) .unchanged else try loadProfile(a, io, profile.?);
    defer policy.deinit(a);
    return rows.select(a, policy);
}

fn selectRegistered(a: Allocator, project: []const packages.Package, user: []const packages.Package, policy: Policy) !RegisteredPlan {
    var retained: std.ArrayList(packages.Package) = .empty;
    errdefer retained.deinit(a);
    var filters: std.ArrayList(FilteredSource) = .empty;
    errdefer {
        for (filters.items) |entry| entry.deinitMembers(a);
        filters.deinit(a);
    }
    personal: for (user) |candidate| {
        if (!policy.allowsRegistered(candidate.path)) continue;
        for (project) |winner| {
            // install persists the resolved local spelling; match it just as
            // the registry does. No display-name, case or filesystem guesses.
            if (std.mem.eql(u8, winner.path, candidate.path)) continue :personal;
        }
        try retained.append(a, candidate);
        if (policy.filters(candidate.path)) |entry| {
            if (entry.members != null or entry.prompt_members != null or entry.skill_members != null) {
                const owned = try entry.cloneMembers(a, candidate.path);
                errdefer owned.deinitMembers(a);
                try filters.append(a, owned);
            }
        }
    }
    // Retain even a project row with both categories disabled: it still
    // shadows the entire personal row before any manifest can be read.
    const user_rows = try retained.toOwnedSlice(a);
    errdefer a.free(user_rows);
    return .{
        .project = project,
        .user = user_rows,
        .personal_filters = try filters.toOwnedSlice(a),
    };
}

fn sameIdentity(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x == y) continue;
        if (builtin.os.tag == .windows and std.fs.path.isSep(x) and std.fs.path.isSep(y)) continue;
        return false;
    }
    // Preserve the registered spelling even on Windows volumes that can
    // distinguish case. This is narrowing, not a path canonicalizer.
    return true;
}

pub fn sourceList(value: std.json.Value) !?[]const std.json.Value {
    if (value != .object) return error.InvalidPackageSelectionSettings;
    const field = value.object.get("packages") orelse return null;
    if (field != .array or field.array.items.len > max_sources) return error.InvalidPackageSelectionList;
    return field.array.items;
}

fn decode(a: Allocator, settings_json: []const u8) !std.json.Parsed(std.json.Value) {
    if (settings_json.len > max_settings_bytes) return error.PackageSelectionSettingsTooLarge;
    const bom = "\xef\xbb\xbf";
    const data = if (std.mem.startsWith(u8, settings_json, bom)) settings_json[bom.len..] else settings_json;
    return std.json.parseFromSlice(std.json.Value, a, data, .{});
}

pub fn parse(a: Allocator, settings_json: []const u8, canonical_profile_path: []const u8) !Policy {
    const decoded = try decode(a, settings_json);
    defer decoded.deinit();
    const declared = (try sourceList(decoded.value)) orelse return .unchanged;
    return parseList(a, declared, canonical_profile_path);
}

/// The only opened path is the existing ordinary profile settings file.
/// For a declared nonempty list, take the profile's canonical identity from
/// that same held directory. The declared package paths remain pure data.
pub fn loadProfile(a: Allocator, io: std.Io, profile: []const u8) !Policy {
    const dir = std.Io.Dir.cwd().openDir(io, profile, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.SymLinkLoop => return .unchanged,
        else => return err,
    };
    defer dir.close(io);
    const data = (try grammar.readOrdinaryChild(a, io, dir, "settings.json", max_settings_bytes, true)) orelse return .unchanged;
    defer a.free(data);
    const decoded = try decode(a, data);
    defer decoded.deinit();
    return profilePolicyForCaptured(a, io, dir, decoded.value);
}

/// Select only previously registered personal packages against the same
/// ordinary profile settings capture used to load configured Markdown.
pub fn profilePolicyFromSettings(a: Allocator, scope: *const grammar.ScopeSettings) !Policy {
    return profilePolicyForCaptured(a, scope.io, scope.dir, scope.parsed.value);
}

fn profilePolicyForCaptured(a: Allocator, io: std.Io, dir: std.Io.Dir, settings: std.json.Value) !Policy {
    const declared = (try sourceList(settings)) orelse return .unchanged;
    if (declared.len == 0) return .{ .only = &.{} };
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try dir.realPath(io, &buffer);
    return parseList(a, declared, buffer[0..length]);
}

fn parseList(a: Allocator, declared: []const std.json.Value, canonical_profile_path: []const u8) !Policy {
    if (declared.len != 0 and !std.fs.path.isAbsolute(canonical_profile_path)) return error.InvalidPackageSelectionBase;
    for (declared) |source| if (source == .object) return parseWithMembers(a, declared, canonical_profile_path);
    // Validate the complete profile list before it can represent a policy.
    for (declared) |source| {
        if (source != .string or !std.mem.startsWith(u8, source.string, "./") or
            !grammar.isPortableRelativePath(source.string[2..])) return error.UnsupportedPackageSelectionSource;
    }
    var selected: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (selected.items) |path| a.free(path);
        selected.deinit(a);
    }
    selection: for (declared) |source| {
        const relative = source.string[2..];
        const path = try std.fs.path.join(a, &.{ canonical_profile_path, relative });
        var transferred = false;
        defer if (!transferred) a.free(path);
        for (selected.items) |prior| if (sameIdentity(path, prior)) continue :selection;
        try selected.append(a, path);
        transferred = true;
    }
    return .{ .only = try selected.toOwnedSlice(a) };
}

fn freeNames(a: Allocator, names: []const []const u8) void {
    for (names) |name| a.free(name);
    a.free(names);
}

fn copyNames(a: Allocator, names: []const []const u8) ![]const []const u8 {
    const copied = try a.alloc([]const u8, names.len);
    var n: usize = 0;
    errdefer {
        for (copied[0..n]) |name| a.free(name);
        a.free(copied);
    }
    for (names) |name| {
        copied[n] = try a.dupe(u8, name);
        n += 1;
    }
    return copied;
}

fn parsePaletteMembers(a: Allocator, value: std.json.Value) ![]const []const u8 {
    if (value != .array or value.array.items.len > packages.max_palette_declarations) return error.InvalidPackagePaletteFilter;
    var normalized: [packages.max_palette_declarations][]const u8 = undefined;
    for (value.array.items, 0..) |item, i| {
        if (item != .string) return error.InvalidPackagePaletteFilter;
        normalized[i] = try packages.literalPaletteMember(item.string);
        for (normalized[0..i]) |prior| {
            if (packages.samePaletteMember(prior, normalized[i])) return error.DuplicatePackagePalettePath;
        }
    }
    return copyNames(a, normalized[0..value.array.items.len]);
}

fn parseMarkdownMembers(a: Allocator, value: std.json.Value, comptime skill: bool) ![]const []const u8 {
    const max = if (skill) packages.max_skill_members else packages.max_prompt_members;
    const invalid = if (skill) error.InvalidPackageSkillFilter else error.InvalidPackagePromptFilter;
    const duplicate = if (skill) error.DuplicatePackageSkillPath else error.DuplicatePackagePromptPath;
    if (value != .array or value.array.items.len > max) return invalid;
    var normalized: [max][]const u8 = undefined;
    for (value.array.items, 0..) |item, i| {
        if (item != .string) return invalid;
        normalized[i] = if (skill) try packages.literalSkillMember(item.string) else try packages.literalPromptMember(item.string);
        for (normalized[0..i]) |prior| {
            if (std.mem.eql(u8, prior, normalized[i])) return duplicate;
        }
    }
    return copyNames(a, normalized[0..value.array.items.len]);
}

pub const ProjectMembers = struct {
    path: []const u8,
    filters: packages.MemberFilters,
};

pub fn projectMemberFilters(selected: []const ProjectMembers, canonical: []const u8) ?packages.MemberFilters {
    for (selected) |entry| {
        if (std.mem.eql(u8, entry.path, canonical)) return entry.filters;
    }
    return null;
}

/// Compile only the trusted project's already captured settings generation.
/// This policy owns no roots; a setting is only a registry key. Selected
/// member strings are copied into the caller's snapshot arena.
pub fn projectMembersFromSettings(a: Allocator, settings: std.json.Value, registered: []const packages.Package) ![]const ProjectMembers {
    if (registered.len == 0) return &.{};
    const entries = (try sourceList(settings)) orelse return &.{};
    var seen: [max_sources][]const u8 = undefined;
    var matching: std.ArrayList(ProjectMembers) = .empty;
    for (entries, 0..) |entry, i| {
        if (entry != .object) return error.UnsupportedProjectPackageMemberSource;
        const source = entry.object.get("source") orelse return error.UnsupportedProjectPackageMemberSource;
        const skills = entry.object.get("skills");
        const prompts = entry.object.get("prompts");
        const fields = 1 + @as(usize, @intFromBool(skills != null)) + @as(usize, @intFromBool(prompts != null));
        if (fields == 1 or entry.object.count() != fields) return error.UnsupportedProjectPackageMemberField;
        const prefix = "path:";
        if (source != .string or !std.mem.startsWith(u8, source.string, prefix))
            return error.UnsupportedProjectPackageMemberSource;
        const key = source.string[prefix.len..];
        if (!packages.isLiteralLocalRegistryIdentity(key)) return error.UnsupportedProjectPackageMemberSource;
        for (seen[0..i]) |prior| {
            if (std.mem.eql(u8, prior, key)) return error.DuplicateProjectPackageMemberSource;
        }
        seen[i] = key;
        const filters: packages.MemberFilters = .{
            .skills = if (skills) |list| try parseMarkdownMembers(a, list, true) else null,
            .prompts = if (prompts) |list| try parseMarkdownMembers(a, list, false) else null,
        };
        for (registered) |row| {
            if (!std.mem.eql(u8, key, row.path)) continue;
            try matching.append(a, .{ .path = row.path, .filters = filters });
            break;
        }
    }
    return matching.toOwnedSlice(a);
}

fn parseWithMembers(a: Allocator, declared: []const std.json.Value, profile: []const u8) !Policy {
    var picks: std.ArrayList(FilteredSource) = .empty;
    errdefer {
        for (picks.items) |item| {
            a.free(item.path);
            item.deinitMembers(a);
        }
        picks.deinit(a);
    }
    selection: for (declared) |entry| {
        const obj = entry == .object;
        const source = if (obj) (entry.object.get("source") orelse return error.UnsupportedPackageSelectionSource) else entry;
        const raw_palettes = if (obj) entry.object.get("themes") else null;
        const raw_prompts = if (obj) entry.object.get("prompts") else null;
        const raw_skills = if (obj) entry.object.get("skills") else null;
        const fields = 1 + @as(usize, @intFromBool(raw_palettes != null)) +
            @as(usize, @intFromBool(raw_prompts != null)) + @as(usize, @intFromBool(raw_skills != null));
        if (obj and entry.object.count() != fields) return error.UnsupportedPackageSelectionField;
        if (source != .string) return error.UnsupportedPackageSelectionSource;
        const identity_prefix = "path:";
        const exact = obj and fields > 1 and std.mem.startsWith(u8, source.string, identity_prefix);
        const path = blk: {
            if (exact) {
                const identity = source.string[identity_prefix.len..];
                if (!packages.isLiteralLocalRegistryIdentity(identity)) return error.UnsupportedPackageSelectionSource;
                break :blk try a.dupe(u8, identity);
            }
            if (!std.mem.startsWith(u8, source.string, "./") or !grammar.isPortableRelativePath(source.string[2..]))
                return error.UnsupportedPackageSelectionSource;
            break :blk try std.fs.path.join(a, &.{ profile, source.string[2..] });
        };
        errdefer a.free(path);
        for (picks.items) |prior| {
            // A profile-relative row can match separators on Windows; an
            // exact identity may not overlap that row's selection either.
            const duplicate = if (exact and prior.exact_registry_path)
                std.mem.eql(u8, path, prior.path)
            else
                sameIdentity(path, prior.path);
            if (!duplicate) continue;
            if (raw_palettes != null or raw_prompts != null or raw_skills != null or
                prior.members != null or prior.prompt_members != null or prior.skill_members != null)
                return error.DuplicateFilteredPackageSelection;
            a.free(path);
            continue :selection;
        }
        var owned = FilteredSource{ .path = path, .members = null, .exact_registry_path = exact };
        errdefer owned.deinitMembers(a);
        if (raw_palettes) |value| owned.members = try parsePaletteMembers(a, value);
        if (raw_prompts) |value| owned.prompt_members = try parseMarkdownMembers(a, value, false);
        if (raw_skills) |value| owned.skill_members = try parseMarkdownMembers(a, value, true);
        try picks.append(a, owned);
    }
    return .{ .only_with_members = try picks.toOwnedSlice(a) };
}

const fixture_base = if (builtin.os.tag == .windows) "C:\\Owned\\agent" else "/Owned/agent";

test "package settings admissions are exact intersections with registered local identities" {
    const t = std.testing;
    const picks = try parse(t.allocator, "\xef\xbb\xbf{\"packages\":[\"./alpha\",\"./alpha\",\"./folder/beta\"]}", fixture_base);
    defer picks.deinit(t.allocator);
    try t.expectEqual(@as(usize, 2), picks.only.len);
    const examples = [_]struct { relative: []const u8, allowed: bool }{
        .{ .relative = "alpha", .allowed = true },
        .{ .relative = "folder/beta", .allowed = true },
        .{ .relative = "Alpha", .allowed = false },
        .{ .relative = "alpha-extra", .allowed = false },
        .{ .relative = "alpha/another", .allowed = false },
        .{ .relative = "beta", .allowed = false },
    };
    for (examples) |item| {
        const path = try std.fs.path.join(t.allocator, &.{ fixture_base, item.relative });
        defer t.allocator.free(path);
        try t.expectEqual(item.allowed, picks.allowsRegistered(path));
    }
    const other = try std.fs.path.join(t.allocator, &.{ fixture_base, "sibling", "alpha" });
    defer t.allocator.free(other);
    try t.expect(!picks.allowsRegistered(other));
}

test "registered local package plan keeps whole project winners and distinct same-name paths" {
    const t = std.testing;
    const shared = fixture_base ++ std.fs.path.sep_str ++ "shared";
    const personal_only = fixture_base ++ std.fs.path.sep_str ++ "personal";
    const project_only = fixture_base ++ std.fs.path.sep_str ++ "project";
    const user = [_]packages.Package{
        .{ .name = "shared fixture", .path = shared },
        .{ .name = "same display", .path = personal_only },
    };
    const project = [_]packages.Package{
        .{ .name = "shared fixture", .path = shared, .skills_enabled = false, .prompts_enabled = false },
        .{ .name = "same display", .path = project_only },
    };

    const plan = try selectRegistered(t.allocator, &project, &user, .unchanged);
    defer t.allocator.free(plan.user);
    try t.expectEqual(@as(usize, 2), plan.project.len);
    try t.expectEqualStrings(shared, plan.project[0].path);
    try t.expect(!plan.project[0].loads(.skills) and !plan.project[0].loads(.prompts));
    try t.expectEqualStrings(project_only, plan.project[1].path);
    try t.expectEqual(@as(usize, 1), plan.user.len);
    try t.expectEqualStrings(personal_only, plan.user[0].path);

    const withheld = try selectRegistered(t.allocator, &.{}, &user, .{ .only = &.{shared} });
    defer t.allocator.free(withheld.user);
    try t.expectEqual(@as(usize, 0), withheld.project.len);
    try t.expectEqual(@as(usize, 1), withheld.user.len);
    try t.expect(withheld.user[0].loads(.skills) and withheld.user[0].loads(.prompts));

    const empty = try selectRegistered(t.allocator, &project, &user, .{ .only = &.{} });
    defer t.allocator.free(empty.user);
    try t.expectEqual(@as(usize, 2), empty.project.len);
    try t.expectEqual(@as(usize, 0), empty.user.len);
}

test "package settings preserve missing versus explicit empty and reject unsupported sources atomically" {
    const t = std.testing;
    const legacy = try parse(t.allocator, "{\"theme\":\"dark\"}", "");
    defer legacy.deinit(t.allocator);
    try t.expect(legacy.allowsRegistered("an already registered name"));
    const empty = try parse(t.allocator, "{\"packages\":[]}", "");
    defer empty.deinit(t.allocator);
    try t.expect(!empty.allowsRegistered("any registered name"));
    try t.expectError(error.InvalidPackageSelectionBase, parse(t.allocator, "{\"packages\":[\"./alpha\"]}", "relative"));
    try t.expectError(error.InvalidPackageSelectionList, parse(t.allocator, "{\"packages\":false}", fixture_base));
    try t.expectError(error.InvalidPackageSelectionSettings, parse(t.allocator, "[]", fixture_base));
    for ([_][]const u8{
        "\"https://example.invalid/repo\"",
        "\"npm:fictional\"",
        "\"git:fictional\"",
        "\"./../escape\"",
        "\"./directory//child\"",
        "\"./con\"",
        "\"./skills/*.md\"",
        "\"./path:stream\"",
        "\"./directory\\\\child\"",
        "\"C:\\\\unowned\"",
        "null",
        "{\"source\":\"./../alpha\"}",
    }) |unsupported| {
        const bytes = try std.fmt.allocPrint(t.allocator, "{{\"packages\":[\"./alpha\",{s}]}}", .{unsupported});
        defer t.allocator.free(bytes);
        try t.expectError(error.UnsupportedPackageSelectionSource, parse(t.allocator, bytes, fixture_base));
    }
}
