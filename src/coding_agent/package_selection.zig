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

    fn hasTypedMembers(self: FilteredSource) bool {
        return self.members != null or self.prompt_members != null or self.skill_members != null;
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

pub fn loadRegisteredForPaletteOwner(a: Allocator, scope: *const grammar.ScopeSettings, trusted_project: ?[]const u8) !RegisteredPlan {
    var rows = try loadRegisteredRows(a, scope.io, null, trusted_project);
    rows.user = try packages.listCapturedPaletteRegistry(a, scope);
    const policy: Policy = if (rows.user.len == 0) .unchanged else try profilePolicyForCaptured(
        a,
        scope.parsed.value,
        HeldProfileBase{ .io = scope.io, .dir = scope.dir },
        false,
    );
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
    }
    // The exact project shadow above is unchanged. Check only personal
    // registrations that the typed policy can actually affect.
    try requireUniqueTypedMatches(retained.items, policy);
    for (retained.items) |candidate| {
        if (policy.filters(candidate.path)) |entry| {
            if (entry.hasTypedMembers()) {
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

fn requireUniqueTypedMatches(retained: []const packages.Package, policy: Policy) !void {
    const entries = switch (policy) {
        .only_with_members => |list| list,
        else => return,
    };
    for (entries) |entry| {
        if (!entry.hasTypedMembers()) continue;
        var first: ?[]const u8 = null;
        for (retained) |row| {
            if (!entry.matchesRegistered(row.path)) continue;
            if (first) |canonical| {
                if (!std.mem.eql(u8, canonical, row.path)) return error.AmbiguousTypedPackageSelection;
            } else {
                first = row.path;
            }
        }
    }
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
    return profilePolicyForCaptured(a, decoded.value, HeldProfileBase{ .io = io, .dir = dir }, false);
}

/// Select only previously registered personal packages against the same
/// ordinary profile settings capture used to load configured Markdown.
pub fn profilePolicyFromSettings(a: Allocator, scope: *const grammar.ScopeSettings) !Policy {
    return profilePolicyForCaptured(a, scope.parsed.value, HeldProfileBase{ .io = scope.io, .dir = scope.dir }, true);
}

const HeldProfileBase = struct {
    io: std.Io,
    dir: std.Io.Dir,

    fn resolve(self: HeldProfileBase, buffer: []u8) ![]const u8 {
        return buffer[0..try self.dir.realPath(self.io, buffer)];
    }
};

const exact_profile_prefix = "path:";

fn allExactMarkdownSources(declared: []const std.json.Value) bool {
    for (declared) |entry| {
        if (entry != .object) return false;
        const source = entry.object.get("source") orelse return false;
        if (source != .string or !std.mem.startsWith(u8, source.string, exact_profile_prefix)) return false;
        const lists = @as(usize, @intFromBool(entry.object.get("skills") != null)) +
            @as(usize, @intFromBool(entry.object.get("prompts") != null));
        if (lists == 0 or entry.object.count() != 1 + lists) return false;
    }
    return true;
}

fn profilePolicyForCaptured(a: Allocator, settings: std.json.Value, base: anytype, comptime markdown_capture: bool) !Policy {
    const declared = (try sourceList(settings)) orelse return .unchanged;
    if (declared.len == 0) return .{ .only = &.{} };
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (markdown_capture and allExactMarkdownSources(declared)) {
        // The profile has already been admitted and read. Exact registry
        // keys do not consume the relative base, even when outside it.
        return parseWithMembers(a, declared, null) catch |invalid| {
            // Keep the former resolution and its error priority for an
            // invalid list. A successful exact parse is the only bypass.
            const profile = try base.resolve(&buffer);
            if (!std.fs.path.isAbsolute(profile)) return error.InvalidPackageSelectionBase;
            return invalid;
        };
    }
    return parseList(a, declared, try base.resolve(&buffer));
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
    selection: for (declared, 0..) |source, i| {
        // Only exact repeats of the validated literal can avoid the join.
        for (declared[0..i]) |prior| {
            if (std.mem.eql(u8, prior.string, source.string)) continue :selection;
        }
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

fn parseMarkdownDenials(a: Allocator, value: std.json.Value, comptime skill: bool) ![]const []const u8 {
    const max = if (skill) packages.max_skill_members else packages.max_prompt_members;
    const invalid = if (skill) error.InvalidPackageSkillFilter else error.InvalidPackagePromptFilter;
    const duplicate = if (skill) error.DuplicatePackageSkillPath else error.DuplicatePackagePromptPath;
    if (value != .array or value.array.items.len > max) return invalid;
    var normalized: [max][]const u8 = undefined;
    for (value.array.items, 0..) |item, i| {
        if (item != .string or item.string.len < 2 or item.string[0] != '-') return invalid;
        const path = item.string[1..];
        const literal = if (skill) try packages.literalSkillMember(path) else try packages.literalPromptMember(path);
        // Only the exact literal and one portable "./" spelling are admitted.
        const spelling = if (std.mem.startsWith(u8, path, "./")) path[2..] else path;
        if (!std.mem.eql(u8, spelling, literal)) return invalid;
        for (normalized[0..i]) |prior| {
            if (std.mem.eql(u8, prior, literal)) return duplicate;
        }
        normalized[i] = literal;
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

const PersonalPackageDelta = struct { path: []const u8, denied: packages.MemberDenials };
const ProjectPalettePaths = [max_sources]?[]const u8;
const no_project_palette_paths = [_]?[]const u8{null} ** max_sources;

pub const ProjectPackagePolicies = struct {
    installed: []const ProjectMembers = &.{},
    personal: []const PersonalPackageDelta = &.{},
    palette_paths: ProjectPalettePaths = no_project_palette_paths,

    pub fn hasPaletteMembers(self: *const ProjectPackagePolicies, canonical: []const u8) bool {
        for (self.palette_paths) |path| {
            if (path) |exact| {
                if (std.mem.eql(u8, exact, canonical)) return true;
            }
        }
        return false;
    }

    pub fn personalDenials(self: ProjectPackagePolicies, canonical: []const u8) packages.MemberDenials {
        for (self.personal) |delta| {
            if (std.mem.eql(u8, delta.path, canonical)) return delta.denied;
        }
        return .{};
    }
};

const ProjectSourceKey = struct {
    path: []const u8,
    requires_registration: bool = false,
};

/// Build registry key bytes only. A relative spelling joins safe segments
/// to the existing project CWD without resolving either input.
fn projectSourceKey(a: Allocator, cwd: []const u8, source: []const u8) !ProjectSourceKey {
    const prefix = "path:";
    if (std.mem.startsWith(u8, source, prefix)) {
        const absolute = source[prefix.len..];
        if (!packages.isLiteralLocalRegistryIdentity(absolute)) return error.UnsupportedProjectPackageMemberSource;
        return .{ .path = absolute };
    }
    if (!std.mem.startsWith(u8, source, "./")) return error.UnsupportedProjectPackageMemberSource;
    const relative = source[2..];
    if (!grammar.isPortableRelativePath(relative) or !packages.isLiteralLocalRegistryIdentity(cwd))
        return error.UnsupportedProjectPackageMemberSource;
    if (builtin.os.tag == .windows and std.mem.indexOfScalar(u8, cwd, '/') != null)
        return error.UnsupportedProjectPackageMemberSource;
    if (relative.len + 1 > std.Io.Dir.max_path_bytes - cwd.len) return error.UnsupportedProjectPackageMemberSource;
    const native_separator: u8 = std.fs.path.sep_str[0];
    const key = try a.alloc(u8, cwd.len + 1 + relative.len);
    errdefer a.free(key);
    @memcpy(key[0..cwd.len], cwd);
    key[cwd.len] = native_separator;
    for (relative, key[cwd.len + 1 ..]) |byte, *out| out.* = if (byte == '/') native_separator else byte;
    if (!packages.isLiteralLocalRegistryIdentity(key)) return error.UnsupportedProjectPackageMemberSource;
    return .{ .path = key, .requires_registration = true };
}

/// Compile only the trusted project's already captured settings generation.
/// This policy owns no roots; a setting is only a registry key. Selected
/// member strings are copied into the caller's snapshot arena.
pub fn projectMembersFromSettings(a: Allocator, settings: std.json.Value, cwd: []const u8, registered: []const packages.Package) ![]const ProjectMembers {
    return (try compileProjectPackagePolicies(a, settings, cwd, registered, null)).installed;
}

/// A project delta can narrow only the retained personal rows, not a raw
/// registration rejected by personal policy or shadowed by an installed row.
pub fn projectPoliciesFromSettings(a: Allocator, settings: std.json.Value, cwd: []const u8, plan: RegisteredPlan) !ProjectPackagePolicies {
    return compileProjectPackagePolicies(a, settings, cwd, plan.project, plan.user);
}

fn requestsProjectDelta(settings: std.json.Value) bool {
    if (settings != .object) return false;
    const entries = settings.object.get("packages") orelse return false;
    if (entries != .array) return false;
    for (entries.array.items) |entry| {
        if (entry == .object and entry.object.contains("autoload")) return true;
    }
    return false;
}

pub fn projectPoliciesFromSettingsWithPalettes(a: Allocator, settings: std.json.Value, cwd: []const u8, plan: RegisteredPlan) !ProjectPackagePolicies {
    return compileProjectPackagePolicyProjection(a, settings, cwd, plan.project, plan.user, true);
}

fn compileProjectPackagePolicies(a: Allocator, settings: std.json.Value, cwd: []const u8, registered: []const packages.Package, retained_personal: ?[]const packages.Package) !ProjectPackagePolicies {
    return compileProjectPackagePolicyProjection(a, settings, cwd, registered, retained_personal, false);
}

fn compileProjectPackagePolicyProjection(
    a: Allocator,
    settings: std.json.Value,
    cwd: []const u8,
    registered: []const packages.Package,
    retained_personal: ?[]const packages.Package,
    allow_palettes: bool,
) !ProjectPackagePolicies {
    if (registered.len == 0 and (retained_personal == null or !requestsProjectDelta(settings))) return .{};
    const entries = (try sourceList(settings)) orelse return .{};
    var seen: [max_sources][]const u8 = undefined;
    var seen_count: usize = 0;
    var matching: std.ArrayList(ProjectMembers) = .empty;
    var deltas: std.ArrayList(PersonalPackageDelta) = .empty;
    var palette_paths = no_project_palette_paths;
    for (entries) |entry| {
        const autoload = if (retained_personal != null and entry == .object) entry.object.get("autoload") else null;
        if (autoload == null and registered.len == 0) continue;
        if (entry != .object) return error.UnsupportedProjectPackageMemberSource;
        const source = entry.object.get("source") orelse return error.UnsupportedProjectPackageMemberSource;
        const skills = entry.object.get("skills");
        const prompts = entry.object.get("prompts");
        const themes = if (allow_palettes and autoload == null) entry.object.get("themes") else null;
        const fields = 1 + @as(usize, @intFromBool(skills != null)) +
            @as(usize, @intFromBool(prompts != null)) + @as(usize, @intFromBool(themes != null));
        if (autoload) |mode| {
            if (mode != .bool or mode.bool) return error.UnsupportedProjectPackageAutoload;
            if (entry.object.count() != fields + 1) return error.UnsupportedProjectPackageMemberField;
        } else if (fields == 1 or entry.object.count() != fields) return error.UnsupportedProjectPackageMemberField;
        if (source != .string) return error.UnsupportedProjectPackageMemberSource;
        if (autoload != null and !std.mem.startsWith(u8, source.string, "path:")) return error.UnsupportedProjectPackageMemberSource;
        const selected = try projectSourceKey(a, cwd, source.string);
        for (seen[0..seen_count]) |prior| {
            if (std.mem.eql(u8, prior, selected.path)) return error.DuplicateProjectPackageMemberSource;
        }
        seen[seen_count] = selected.path;
        seen_count += 1;

        const match: ?[]const u8 = for (registered) |row| {
            if (std.mem.eql(u8, selected.path, row.path)) break row.path;
        } else null;
        if (autoload != null) {
            if (match != null) return error.UnsupportedProjectPackageMemberField;
            const denied: packages.MemberDenials = .{
                .skills = if (skills) |list| try parseMarkdownDenials(a, list, true) else &.{},
                .prompts = if (prompts) |list| try parseMarkdownDenials(a, list, false) else &.{},
            };
            const personal_path = for (retained_personal.?) |row| {
                if (std.mem.eql(u8, selected.path, row.path)) break row.path;
            } else return error.UnboundPersonalPackageDelta;
            try deltas.append(a, .{ .path = personal_path, .denied = denied });
            continue;
        }

        const filters: packages.MemberFilters = .{
            .skills = if (skills) |list| try parseMarkdownMembers(a, list, true) else null,
            .prompts = if (prompts) |list| try parseMarkdownMembers(a, list, false) else null,
        };
        if (themes) |value| {
            const validated = try parsePaletteMembers(a, value);
            defer freeNames(a, validated);
            // Keep the stored row's identity, not the setting spelling.
            // A valid typed empty list still declares a member policy.
            palette_paths[seen_count - 1] = match orelse return error.UnregisteredProjectPackageMemberSource;
        }
        if (match) |registered_path| {
            // Palette-only declarations do not switch Markdown to its held-member lane.
            if (themes == null or skills != null or prompts != null)
                try matching.append(a, .{ .path = registered_path, .filters = filters });
        } else if (selected.requires_registration) {
            return error.UnregisteredProjectPackageMemberSource;
        }
    }
    return .{
        .installed = try matching.toOwnedSlice(a),
        .personal = try deltas.toOwnedSlice(a),
        .palette_paths = palette_paths,
    };
}

const ProjectPaletteRow = struct { path: []const u8, members: []const []const u8 };

pub const ProjectPaletteFilters = struct {
    rows: []const ProjectPaletteRow = &.{},

    pub fn forPath(self: ProjectPaletteFilters, path: []const u8) ?[]const []const u8 {
        for (self.rows) |row| if (std.mem.eql(u8, path, row.path)) return row.members;
        return null;
    }
};

/// A palette projection only. The caller already holds the trusted project's
/// ordinary settings generation and has selected the admitted project rows.
pub fn projectPaletteFiltersFromSettings(a: Allocator, settings: std.json.Value, cwd: []const u8, registered: []const packages.Package) !ProjectPaletteFilters {
    if (registered.len == 0 or settings != .object) return .{};
    const entries = settings.object.get("packages") orelse return .{};
    if (entries != .array) return .{};
    for (entries.array.items) |entry| {
        if (entry == .object and entry.object.contains("themes")) break;
    } else return .{};
    if (entries.array.items.len > max_sources) return error.InvalidPackageSelectionList;

    var rows: std.ArrayList(ProjectPaletteRow) = .empty;
    for (entries.array.items) |entry| {
        if (entry != .object) continue;
        const themes = entry.object.get("themes") orelse continue;
        const source = entry.object.get("source") orelse return error.UnsupportedProjectPackageMemberSource;
        const fields = 2 + @as(usize, @intFromBool(entry.object.contains("skills"))) +
            @as(usize, @intFromBool(entry.object.contains("prompts")));
        if (entry.object.count() != fields) return error.UnsupportedProjectPackageMemberField;
        if (source != .string) return error.UnsupportedProjectPackageMemberSource;
        const key = try projectSourceKey(a, cwd, source.string);
        const selected = for (registered) |row| {
            if (std.mem.eql(u8, key.path, row.path)) break row.path;
        } else return error.UnregisteredProjectPackageMemberSource;
        for (rows.items) |row| {
            if (std.mem.eql(u8, selected, row.path)) return error.DuplicateProjectPackageMemberSource;
        }
        try rows.append(a, .{ .path = selected, .members = try parsePaletteMembers(a, themes) });
    }
    return .{ .rows = try rows.toOwnedSlice(a) };
}

fn parseWithMembers(a: Allocator, declared: []const std.json.Value, profile: ?[]const u8) !Policy {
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
        const exact = obj and fields > 1 and std.mem.startsWith(u8, source.string, exact_profile_prefix);
        const path = blk: {
            if (exact) {
                const identity = source.string[exact_profile_prefix.len..];
                if (!packages.isLiteralLocalRegistryIdentity(identity)) return error.UnsupportedPackageSelectionSource;
                break :blk try a.dupe(u8, identity);
            }
            if (!std.mem.startsWith(u8, source.string, "./") or !grammar.isPortableRelativePath(source.string[2..]))
                return error.UnsupportedPackageSelectionSource;
            const relative_base = profile orelse return error.InvalidPackageSelectionBase;
            break :blk try std.fs.path.join(a, &.{ relative_base, source.string[2..] });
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

test "typed selection does not merge separator spellings or undo exact project shadow" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const left = fixture_base ++ std.fs.path.sep_str ++ "bound";
    const different = fixture_base ++ std.fs.path.sep_str ++ "other";
    const exact_settings = try std.json.Stringify.valueAlloc(a, .{
        .packages = [_]struct { source: []const u8, prompts: []const []const u8 }{.{
            .source = try std.fmt.allocPrint(a, "path:{s}", .{left}),
            .prompts = &.{"prompts/selected.md"},
        }},
    }, .{});
    const exact = try parse(a, exact_settings, fixture_base);
    defer exact.deinit(a);
    const distinct = [_]packages.Package{
        .{ .name = "one", .path = left },
        .{ .name = "two", .path = different },
    };
    const exact_plan = try selectRegistered(a, &.{}, &distinct, exact);
    try t.expectEqual(@as(usize, 1), exact_plan.user.len);
    try t.expectEqualStrings(left, exact_plan.user[0].path);

    // The existing separator exception is Windows-only, not a new identity
    // comparison. The fixture never resolves or opens these spellings.
    if (comptime builtin.os.tag == .windows) {
        const alternate = fixture_base ++ "/bound";
        const rows = [_]packages.Package{
            .{ .name = "one", .path = left },
            .{ .name = "two", .path = alternate },
        };
        const typed = try parse(a, "{\"packages\":[{\"source\":\"./bound\",\"prompts\":[]}]}", fixture_base);
        defer typed.deinit(a);
        try t.expectError(error.AmbiguousTypedPackageSelection, selectRegistered(a, &.{}, &rows, typed));
        const exact_one = try selectRegistered(a, &.{}, &rows, exact);
        try t.expectEqual(@as(usize, 1), exact_one.user.len);
        try t.expectEqualStrings(left, exact_one.user[0].path);

        const exact_project = [_]packages.Package{.{ .name = "one", .path = left, .prompts_enabled = false }};
        const after_shadow = try selectRegistered(a, &exact_project, &rows, typed);
        try t.expectEqual(@as(usize, 1), after_shadow.project.len);
        try t.expectEqualStrings(left, after_shadow.project[0].path);
        try t.expectEqual(@as(usize, 1), after_shadow.user.len);
        try t.expectEqualStrings(alternate, after_shadow.user[0].path);

        const legacy = try parse(a, "{\"packages\":[\"./bound\"]}", fixture_base);
        defer legacy.deinit(a);
        const legacy_plan = try selectRegistered(a, &.{}, &rows, legacy);
        const default_plan = try selectRegistered(a, &.{}, &rows, .unchanged);
        try t.expectEqual(@as(usize, 2), legacy_plan.user.len);
        try t.expectEqual(@as(usize, 2), default_plan.user.len);
        try t.expectEqualStrings(left, legacy_plan.user[0].path);
        try t.expectEqualStrings(alternate, legacy_plan.user[1].path);
    }
}

test "project relative member keys use only literal CWD and ordinary portable segments" {
    const t = std.testing;
    const a = t.allocator;
    const expected = fixture_base ++ std.fs.path.sep_str ++ "vendor" ++ std.fs.path.sep_str ++ "local-package";
    const relative = try projectSourceKey(a, fixture_base, "./vendor/local-package");
    defer a.free(relative.path);
    try t.expect(relative.requires_registration);
    try t.expectEqualStrings(expected, relative.path);

    const absolute = try projectSourceKey(a, ".", "path:" ++ expected);
    try t.expect(!absolute.requires_registration);
    try t.expectEqualStrings(expected, absolute.path);
    try t.expectError(error.UnsupportedProjectPackageMemberSource, projectSourceKey(a, ".", "./local-package"));
    try t.expectError(error.UnsupportedProjectPackageMemberSource, projectSourceKey(a, fixture_base ++ std.fs.path.sep_str, "./local-package"));
    for ([_][]const u8{
        "./",                      "../local-package",        "./vendor/../local-package", "./vendor//local-package",
        "./vendor\\local-package", "./vendor/local-package/", "./.hidden",                 "./vendor/NUL.md",
        "https://invalid.example",
    }) |spelling| try t.expectError(error.UnsupportedProjectPackageMemberSource, projectSourceKey(a, fixture_base, spelling));
}

test "captured exact personal Markdown needs no relative profile base" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Fixture = struct {
        calls: *usize,
        allowed_base: ?[]const u8 = null,

        fn resolve(self: @This(), _: []u8) error{FixtureProfileBaseDenied}![]const u8 {
            self.calls.* += 1;
            return self.allowed_base orelse error.FixtureProfileBaseDenied;
        }

        fn policy(self: @This(), alloc: Allocator, raw: []const u8, comptime markdown_capture: bool) !Policy {
            const decoded = try decode(alloc, raw);
            defer decoded.deinit();
            return profilePolicyForCaptured(alloc, decoded.value, self, markdown_capture);
        }
    };
    const admitted = if (builtin.os.tag == .windows) "C:\\Owned\\shared-package" else "/Owned/shared-package";
    const relative = fixture_base ++ std.fs.path.sep_str ++ "relative";
    const exact = try std.fmt.allocPrint(a, "path:{s}", .{admitted});
    const Pick = struct {
        source: []const u8,
        skills: []const []const u8 = &.{},
        prompts: []const []const u8 = &.{"prompts/picked.md"},
    };
    const entry = try std.json.Stringify.valueAlloc(a, Pick{ .source = exact }, .{});
    const all_exact = try std.fmt.allocPrint(a, "{{\"packages\":[{s}]}}", .{entry});
    const mixed = try std.fmt.allocPrint(a, "{{\"packages\":[{s},\"./relative\"]}}", .{entry});
    const ThemePick = struct { source: []const u8, themes: []const []const u8 };
    const themes_only = try std.json.Stringify.valueAlloc(a, .{
        .packages = [_]ThemePick{.{ .source = exact, .themes = &.{"palettes/rose.json"} }},
    }, .{});
    const InvalidPick = struct { source: []const u8, prompts: bool };
    const invalid_exact = try std.json.Stringify.valueAlloc(a, .{
        .packages = [_]InvalidPick{.{ .source = exact, .prompts = false }},
    }, .{});
    var calls: usize = 0;
    const deny: Fixture = .{ .calls = &calls };
    const allowed: Fixture = .{ .calls = &calls, .allowed_base = fixture_base };
    const registrations = [_]packages.Package{
        .{ .name = "retained-package", .path = admitted },
        .{ .name = "relative-package", .path = relative },
    };

    const selected = try deny.policy(a, all_exact, true);
    defer selected.deinit(a);
    try t.expectEqual(@as(usize, 0), calls);
    const plan = try selectRegistered(a, &.{}, &registrations, selected);
    try t.expectEqual(@as(usize, 1), plan.user.len);
    try t.expectEqualStrings(admitted, plan.user[0].path);
    const prompt_members = plan.personalPromptMembers(admitted) orelse return error.TestUnexpectedResult;
    const skill_members = plan.personalSkillMembers(admitted) orelse return error.TestUnexpectedResult;
    try t.expectEqual(@as(usize, 1), prompt_members.len);
    try t.expectEqualStrings("prompts/picked.md", prompt_members[0]);
    try t.expectEqual(@as(usize, 0), skill_members.len);

    // Same captured bytes, old entry point: never change legacy/theme base handling.
    try t.expectError(error.FixtureProfileBaseDenied, deny.policy(a, all_exact, false));
    try t.expectEqual(@as(usize, 1), calls);
    for ([_][]const u8{ mixed, "{\"packages\":[\"./relative\"]}", themes_only, invalid_exact }) |raw| {
        const previous = calls;
        try t.expectError(error.FixtureProfileBaseDenied, deny.policy(a, raw, true));
        try t.expectEqual(previous + 1, calls);
    }
    try t.expectError(error.InvalidPackagePromptFilter, allowed.policy(a, invalid_exact, true));
    try t.expectEqual(@as(usize, 6), calls);

    const normal = try allowed.policy(a, mixed, true);
    defer normal.deinit(a);
    const mixed_plan = try selectRegistered(a, &.{}, &registrations, normal);
    try t.expectEqual(@as(usize, 7), calls);
    try t.expectEqual(@as(usize, 2), mixed_plan.user.len);
    try t.expectEqualStrings(admitted, mixed_plan.user[0].path);
    try t.expectEqualStrings(relative, mixed_plan.user[1].path);
    try t.expect(mixed_plan.personalPromptMembers(relative) == null);

    const no_packages = try deny.policy(a, "{\"packages\":[]}", true);
    defer no_packages.deinit(a);
    try t.expect(no_packages == .only);
    try t.expectEqual(@as(usize, 0), no_packages.only.len);
    const absent = try deny.policy(a, "{}", true);
    defer absent.deinit(a);
    try t.expect(absent == .unchanged);
    try t.expectEqual(@as(usize, 7), calls);
}

test "legacy package selection skips exact repeated literals before allocating paths" {
    const t = std.testing;
    const first: std.json.Value = .{ .string = "./zeta" };
    const second: std.json.Value = .{ .string = "./alpha" };
    const unique = [_]std.json.Value{ first, second };
    const repeated = [_]std.json.Value{ first, first, second, first, second };

    var unique_buffer: [1024]u8 align(@alignOf([]const u8)) = undefined;
    var repeated_buffer: [1024]u8 align(@alignOf([]const u8)) = undefined;
    var unique_fixed = std.heap.FixedBufferAllocator.init(&unique_buffer);
    var repeated_fixed = std.heap.FixedBufferAllocator.init(&repeated_buffer);
    var unique_tracker = t.FailingAllocator.init(unique_fixed.allocator(), .{});
    var repeated_tracker = t.FailingAllocator.init(repeated_fixed.allocator(), .{});
    {
        const a = unique_tracker.allocator();
        const b = repeated_tracker.allocator();
        const one = try parseList(a, &unique, fixture_base);
        defer one.deinit(a);
        const repeated_policy = try parseList(b, &repeated, fixture_base);
        defer repeated_policy.deinit(b);
        try t.expectEqual(@as(usize, 2), one.only.len);
        try t.expectEqual(one.only.len, repeated_policy.only.len);
        try t.expectEqualStrings(fixture_base ++ std.fs.path.sep_str ++ "zeta", one.only[0]);
        try t.expectEqualStrings(fixture_base ++ std.fs.path.sep_str ++ "alpha", one.only[1]);
        for (one.only, repeated_policy.only) |expected, observed| try t.expectEqualStrings(expected, observed);
        try t.expect(unique_tracker.alloc_index != 0);
        try t.expectEqual(unique_tracker.alloc_index, repeated_tracker.alloc_index);
        try t.expectEqual(unique_tracker.allocated_bytes, repeated_tracker.allocated_bytes);
    }
    try t.expectEqual(unique_tracker.allocated_bytes, unique_tracker.freed_bytes);
    try t.expectEqual(repeated_tracker.allocated_bytes, repeated_tracker.freed_bytes);

    var refuse = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    const a = refuse.allocator();
    try t.expectError(error.UnsupportedPackageSelectionSource, parseList(a, &.{ first, first, second, .{ .bool = false } }, fixture_base));
    try t.expect(!refuse.has_induced_failure);
    try t.expectEqual(@as(usize, 0), refuse.alloc_index);
    try t.expectError(error.OutOfMemory, parseList(a, &unique, fixture_base));
    try t.expect(refuse.has_induced_failure);
}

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

test "project Markdown denials retain exact members with one portable dot prefix" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Fixture = struct {
        fn readDenialList(alloc: Allocator, input: anytype, comptime for_skills: bool) ![]const []const u8 {
            const bytes = try std.json.Stringify.valueAlloc(alloc, input, .{});
            const parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
            defer parsed.deinit();
            return parseMarkdownDenials(alloc, parsed.value, for_skills);
        }
    };

    inline for (.{ true, false }) |skill| {
        const member = if (skill) "skills/example/SKILL.md" else "prompts/example.md";
        const bare = try std.fmt.allocPrint(a, "-{s}", .{member});
        const dotted = try std.fmt.allocPrint(a, "-./{s}", .{member});
        const plain = try Fixture.readDenialList(a, [_][]const u8{bare}, skill);
        const prefixed = try Fixture.readDenialList(a, [_][]const u8{dotted}, skill);
        try t.expectEqual(@as(usize, 1), plain.len);
        try t.expectEqual(@as(usize, 1), prefixed.len);
        try t.expectEqualStrings(member, plain[0]);
        try t.expectEqualStrings(plain[0], prefixed[0]);
        try t.expectEqual(@as(usize, 0), (try Fixture.readDenialList(a, [_][]const u8{}, skill)).len);

        const duplicate = if (skill) error.DuplicatePackageSkillPath else error.DuplicatePackagePromptPath;
        try t.expectError(duplicate, Fixture.readDenialList(a, [_][]const u8{ bare, dotted }, skill));
        try t.expectError(duplicate, Fixture.readDenialList(a, [_][]const u8{ dotted, bare }, skill));
        try t.expectError(duplicate, Fixture.readDenialList(a, [_][]const u8{ dotted, dotted }, skill));

        const bad_filter = if (skill) error.InvalidPackageSkillFilter else error.InvalidPackagePromptFilter;
        try t.expectError(bad_filter, Fixture.readDenialList(a, [_][]const u8{"+./prompts/example.md"}, skill));
        try t.expectError(bad_filter, Fixture.readDenialList(a, [_]bool{false}, skill));
        try t.expectError(bad_filter, Fixture.readDenialList(a, true, skill));

        const bad_path = if (skill) error.InvalidPackageSkillPath else error.InvalidPackagePromptPath;
        for ([_][]const u8{
            "-./",
            "-././prompts/example.md",
            "-./../prompts/example.md",
            "-../prompts/example.md",
            "-/prompts/example.md",
            "-C:/prompts/example.md",
            "-.\\prompts\\example.md",
            "-./prompts\\example.md",
            "-./prompts//example.md",
            "-./prompts/./example.md",
            "-./prompts/*.md",
        }) |invalid_path| try t.expectError(bad_path, Fixture.readDenialList(a, [_][]const u8{invalid_path}, skill));
    }
}
