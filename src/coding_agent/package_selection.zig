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

    /// Typed lists of any resource category preclude conventional palette discovery.
    pub fn personalHasTypedMembers(self: RegisteredPlan, canonical_path: []const u8) bool {
        return if (self.personalFilter(canonical_path)) |entry| entry.hasTypedMembers() else false;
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
        return parseWithMembers(a, declared, null, false) catch |invalid| {
            // Keep the former resolution and its error priority for an
            // invalid list. A successful exact parse is the only bypass.
            const profile = try base.resolve(&buffer);
            if (!std.fs.path.isAbsolute(profile)) return error.InvalidPackageSelectionBase;
            return invalid;
        };
    }
    return parseListWithHeldSibling(a, declared, try base.resolve(&buffer), true);
}

fn parseList(a: Allocator, declared: []const std.json.Value, canonical_profile_path: []const u8) !Policy {
    return parseListWithHeldSibling(a, declared, canonical_profile_path, false);
}

fn parseListWithHeldSibling(a: Allocator, declared: []const std.json.Value, canonical_profile_path: []const u8, held_sibling: bool) !Policy {
    if (declared.len != 0 and !std.fs.path.isAbsolute(canonical_profile_path)) return error.InvalidPackageSelectionBase;
    for (declared) |source| if (source == .object) return parseWithMembers(a, declared, canonical_profile_path, held_sibling);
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

fn subtractPersonalPaletteMembers(a: Allocator, plan: RegisteredPlan, path: []const u8, value: std.json.Value, allow_bang: bool) ![]const []const u8 {
    for (plan.project) |row| {
        if (std.mem.eql(u8, row.path, path)) return error.UnsupportedProjectPackageMemberField;
    }
    const retained = for (plan.user) |row| {
        if (std.mem.eql(u8, row.path, path)) break row.path;
    } else return error.UnboundPersonalPackageDelta;
    const inherited = plan.personalPaletteMembers(retained) orelse return error.ProjectPackageDeltaRequiresTypedMembers;
    const max = packages.max_palette_declarations;
    if (inherited.len > max or value != .array or value.array.items.len > max) return error.InvalidPackagePaletteFilter;
    var removed = [_]bool{false} ** max;
    var removed_count: usize = 0;
    for (value.array.items) |item| {
        if (item != .string or item.string.len < 2 or (item.string[0] != '-' and !(allow_bang and item.string[0] == '!'))) return error.InvalidPackagePaletteFilter;
        const raw = item.string[1..];
        if (item.string[0] == '!' and std.mem.indexOfScalar(u8, raw, '*') != null) {
            const spelling = if (std.mem.startsWith(u8, raw, "./")) raw[2..] else raw;
            const pattern = InstalledProjectWildcard.parse(spelling, .palette) orelse return error.InvalidPackagePalettePath;
            var matched = false;
            for (inherited, 0..) |name, index| {
                if (!pattern.matches(name)) continue;
                if (removed[index]) return error.DuplicatePackagePalettePath;
                removed[index] = true;
                removed_count += 1;
                matched = true;
            }
            if (!matched) return error.InvalidPackagePaletteFilter;
            continue;
        }
        const member = try packages.literalPaletteMember(raw);
        // A bang exclusion is a literal relative member with a parent;
        // the optional "./" spelling cannot turn a bare filename into one.
        if (item.string[0] == '!' and std.mem.indexOfScalar(u8, member, '/') == null) return error.InvalidPackagePaletteFilter;
        const index = for (inherited, 0..) |name, i| {
            if (std.mem.eql(u8, name, member)) break i;
        } else return error.InvalidPackagePaletteFilter;
        if (removed[index]) return error.DuplicatePackagePalettePath;
        removed[index] = true;
        removed_count += 1;
    }
    // One bounded wildcard can remove several inherited positives; only
    // the actual matched count contributes to the resulting capacity.
    const remaining = try a.alloc([]const u8, inherited.len - removed_count);
    var count: usize = 0;
    for (inherited, 0..) |name, i| {
        if (removed[i]) continue;
        remaining[count] = name;
        count += 1;
    }
    return remaining;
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

const InstalledProjectMemberKind = enum { skill, prompt, palette };

fn sameInstalledProjectMember(comptime kind: InstalledProjectMemberKind, left: []const u8, right: []const u8) bool {
    return if (kind == .palette) packages.samePaletteMember(left, right) else std.mem.eql(u8, left, right);
}

fn literalInstalledSkillExclusion(raw: []const u8) ![]const u8 {
    const path = if (std.mem.startsWith(u8, raw, "./")) raw[2..] else raw;
    if (!grammar.isPortableRelativePath(path)) return error.InvalidPackageSkillPath;
    return path;
}

fn installedSkillMarkerParent(positives: []const []const u8, path: []const u8) !?usize {
    const marker = "/SKILL.md";
    var selected: ?usize = null;
    for (positives, 0..) |member, index| {
        if (!std.mem.endsWith(u8, member, marker)) continue;
        if (!std.mem.eql(u8, member[0 .. member.len - marker.len], path)) continue;
        if (selected != null) return error.InvalidPackageSkillFilter;
        selected = index;
    }
    return selected;
}

const InstalledProjectWildcard = struct {
    parent: []const u8,
    before: []const u8,
    after: []const u8,

    fn parse(raw: []const u8, comptime kind: InstalledProjectMemberKind) ?InstalledProjectWildcard {
        const extension = if (kind == .palette) ".json" else ".md";
        // Borrow the existing bounded portable pattern grammar for syntax
        // only. This lane admits exactly one star in the final filename
        // beneath a literal parent and never matches a basename/ancestor.
        if (!std.mem.endsWith(u8, raw, extension) or std.mem.count(u8, raw, "*") != 1 or
            std.mem.indexOfScalar(u8, raw, '?') != null or grammar.FilterMetadata.compile(raw) == null)
            return null;
        const slash = std.mem.lastIndexOfScalar(u8, raw, '/') orelse return null;
        const star = std.mem.indexOfScalar(u8, raw, '*').?;
        if (star <= slash or !grammar.isPortableRelativePath(raw[0..slash])) return null;
        return .{ .parent = raw[0 .. slash + 1], .before = raw[slash + 1 .. star], .after = raw[star + 1 ..] };
    }

    fn matches(self: InstalledProjectWildcard, positive: []const u8) bool {
        // The positive is already a category-validated portable literal.
        // Keep the registry identity byte-exact even on Windows; '*' can
        // consume zero or more bytes of this one leaf, never a separator.
        if (!std.mem.startsWith(u8, positive, self.parent)) return false;
        const leaf = positive[self.parent.len..];
        return std.mem.indexOfScalar(u8, leaf, '/') == null and
            leaf.len >= self.before.len + self.after.len and
            std.mem.startsWith(u8, leaf, self.before) and
            std.mem.endsWith(u8, leaf, self.after);
    }
};

// Negative entries can only subtract from the same held registered row's
// explicit literal positives. They cannot introduce a filesystem candidate.
fn parseInstalledProjectMembers(a: Allocator, value: std.json.Value, comptime kind: InstalledProjectMemberKind, held_registered: bool) ![]const []const u8 {
    const max = switch (kind) {
        .skill => packages.max_skill_members,
        .prompt => packages.max_prompt_members,
        .palette => packages.max_palette_declarations,
    };
    const signed = if (held_registered and value == .array and value.array.items.len <= max) found: {
        for (value.array.items) |item| {
            if (item == .string and (std.mem.startsWith(u8, item.string, "-") or std.mem.startsWith(u8, item.string, "!") or std.mem.startsWith(u8, item.string, "+"))) break :found true;
        }
        break :found false;
    } else false;
    if (!signed) return switch (kind) {
        .skill => parseMarkdownMembers(a, value, true),
        .prompt => parseMarkdownMembers(a, value, false),
        .palette => parsePaletteMembers(a, value),
    };

    const invalid = switch (kind) {
        .skill => error.InvalidPackageSkillFilter,
        .prompt => error.InvalidPackagePromptFilter,
        .palette => error.InvalidPackagePaletteFilter,
    };
    const duplicate = switch (kind) {
        .skill => error.DuplicatePackageSkillPath,
        .prompt => error.DuplicatePackagePromptPath,
        .palette => error.DuplicatePackagePalettePath,
    };
    const invalid_path = switch (kind) {
        .skill => error.InvalidPackageSkillPath,
        .prompt => error.InvalidPackagePromptPath,
        .palette => error.InvalidPackagePalettePath,
    };
    var positives: [max][]const u8 = undefined;
    var exclusions: [max][]const u8 = undefined;
    var restorations: [max][]const u8 = undefined;
    var wildcards: [max]InstalledProjectWildcard = undefined;
    var forced_exclusion: [max]bool = undefined;
    var positive_count: usize = 0;
    var exclusion_count: usize = 0;
    var restoration_count: usize = 0;
    var wildcard_count: usize = 0;
    for (value.array.items) |item| {
        if (item != .string) return invalid;
        const literal_only = std.mem.startsWith(u8, item.string, "!");
        const subtract = literal_only or std.mem.startsWith(u8, item.string, "-");
        const restore = std.mem.startsWith(u8, item.string, "+");
        const raw = if (subtract or restore) item.string[1..] else item.string;
        if (literal_only and std.mem.indexOfScalar(u8, raw, '*') != null) {
            // No pattern carries into a loader. This representation will
            // be intersected with the explicit positive list below.
            wildcards[wildcard_count] = InstalledProjectWildcard.parse(raw, kind) orelse return invalid_path;
            wildcard_count += 1;
            continue;
        }
        const member = switch (kind) {
            .skill => if (subtract and !literal_only) try literalInstalledSkillExclusion(raw) else packages.literalSkillMember(raw) catch |err| parent: {
                if (!restore) return err;
                const path = try literalInstalledSkillExclusion(raw);
                if (std.mem.indexOfScalar(u8, path, '/') == null) return err;
                break :parent path;
            },
            .prompt => try packages.literalPromptMember(raw),
            .palette => try packages.literalPaletteMember(raw),
        };
        // This bounded negative literal may only name an existing fully
        // relative file. No basename, parent, wildcard or alias is introduced.
        if (literal_only and (!std.mem.eql(u8, raw, member) or std.mem.indexOfScalar(u8, member, '/') == null)) return invalid_path;
        const names = if (subtract) &exclusions else if (restore) &restorations else &positives;
        const count = if (subtract) &exclusion_count else if (restore) &restoration_count else &positive_count;
        for (names[0..count.*]) |prior| {
            if (sameInstalledProjectMember(kind, prior, member)) return duplicate;
        }
        names[count.*] = member;
        if (subtract) forced_exclusion[count.*] = !literal_only;
        count.* += 1;
    }
    // No signed-only list may imply all manifest resources. Preserve the
    // prior path refusal for a '+' that has no explicit positive member.
    if (positive_count == 0) return if (restoration_count != 0) invalid_path else invalid;

    var wildcard_removed = [_]bool{false} ** max;
    for (wildcards[0..wildcard_count]) |pattern| {
        var matched = false;
        for (positives[0..positive_count], 0..) |member, i| {
            if (!pattern.matches(member)) continue;
            if (wildcard_removed[i]) return duplicate;
            wildcard_removed[i] = true;
            matched = true;
        }
        if (!matched) return invalid;
    }
    var soft_removed = wildcard_removed;
    var forced_removed = [_]bool{false} ** max;
    for (exclusions[0..exclusion_count], forced_exclusion[0..exclusion_count]) |member, forced| {
        // Preserve byte-exact normalized identity; no case or path aliases
        // are introduced by subtraction, even for an admitted palette list.
        const exact: ?usize = for (positives[0..positive_count], 0..) |name, i| {
            if (std.mem.eql(u8, member, name)) break i;
        } else null;
        // Preserve the existing exact-file decision first. Only an unmatched
        // signed '-' skill exclusion can name one immediate listed marker
        // parent; a literal '!' is exact-file-only.
        const index = exact orelse if (kind == .skill and forced)
            (try installedSkillMarkerParent(positives[0..positive_count], member)) orelse return invalid
        else
            return invalid;
        // A wildcard cannot overlap another wildcard or a literal soft
        // exclusion. Preserve all former literal/mapped collisions; only
        // one exact forced file exclusion may also cover a wildcard match,
        // so it remains final even when '+' restores that matched member.
        if (forced_removed[index] or
            (soft_removed[index] and !(wildcard_removed[index] and forced and exact != null)))
            return duplicate;
        if (forced) forced_removed[index] = true else soft_removed[index] = true;
    }

    var restored = [_]bool{false} ** max;
    for (restorations[0..restoration_count]) |member| {
        // Exact listed files win, including an otherwise ambiguous .md
        // spelling. A held skill parent can restore only its listed marker.
        const exact: ?usize = for (positives[0..positive_count], 0..) |name, i| {
            if (std.mem.eql(u8, member, name)) break i;
        } else null;
        const index = exact orelse if (kind == .skill and std.mem.indexOfScalar(u8, member, '/') != null)
            (try installedSkillMarkerParent(positives[0..positive_count], member)) orelse return invalid_path
        else
            return invalid_path;
        if (restored[index]) return duplicate;
        restored[index] = true;
    }

    // Positive selection, then !, then +, then -. Unaffected members keep
    // their order; restored members append in original positive order.
    // A final forced exclusion always wins over a restoration.
    var remaining: [max][]const u8 = undefined;
    var kept: usize = 0;
    for (positives[0..positive_count], 0..) |name, i| {
        if (soft_removed[i] or forced_removed[i]) continue;
        remaining[kept] = name;
        kept += 1;
    }
    for (positives[0..positive_count], 0..) |name, i| {
        if (!soft_removed[i] or !restored[i] or forced_removed[i]) continue;
        remaining[kept] = name;
        kept += 1;
    }
    // Even complete exhaustion is an explicit typed empty selection.
    return copyNames(a, remaining[0..kept]);
}

const PersonalBangMembers = union(enum) {
    unbound,
    untyped,
    members: []const []const u8,

    fn inherited(self: PersonalBangMembers) ![]const []const u8 {
        return switch (self) {
            .unbound => error.UnboundPersonalPackageDelta,
            .untyped => error.ProjectPackageDeltaRequiresTypedMembers,
            .members => |members| members,
        };
    }
};

// Only the held project settings projection may supply this inherited
// membership proof. The old minus parser never requires or widens it.
fn personalBangMembers(held_plan: ?RegisteredPlan, retained: ?[]const u8, comptime skill: bool) ?PersonalBangMembers {
    const plan = held_plan orelse return null;
    const path = retained orelse return .unbound;
    const inherited = (if (skill) plan.personalSkillMembers(path) else plan.personalPromptMembers(path)) orelse return .untyped;
    return .{ .members = inherited };
}

fn parseMarkdownDenials(a: Allocator, value: std.json.Value, comptime skill: bool) ![]const []const u8 {
    return parseMarkdownDenialsWithBang(a, value, skill, null);
}

// A wildcard expands only into the same exact literal denial list used
// by the existing Markdown loader. Refuse overlaps and bound the result,
// including unrelated legacy literal minuses, before any package access.
fn appendMarkdownDenial(normalized: [][]const u8, count: *usize, member: []const u8, comptime skill: bool) !void {
    const invalid = if (skill) error.InvalidPackageSkillFilter else error.InvalidPackagePromptFilter;
    const duplicate = if (skill) error.DuplicatePackageSkillPath else error.DuplicatePackagePromptPath;
    for (normalized[0..count.*]) |prior| {
        if (std.mem.eql(u8, prior, member)) return duplicate;
    }
    if (count.* == normalized.len) return invalid;
    normalized[count.*] = member;
    count.* += 1;
}

fn parseMarkdownDenialsWithBang(a: Allocator, value: std.json.Value, comptime skill: bool, bang: ?PersonalBangMembers) ![]const []const u8 {
    const max = if (skill) packages.max_skill_members else packages.max_prompt_members;
    const invalid = if (skill) error.InvalidPackageSkillFilter else error.InvalidPackagePromptFilter;
    const invalid_path = if (skill) error.InvalidPackageSkillPath else error.InvalidPackagePromptPath;
    if (value != .array or value.array.items.len > max) return invalid;
    var normalized: [max][]const u8 = undefined;
    var count: usize = 0;
    for (value.array.items) |item| {
        if (item != .string or item.string.len < 2 or (item.string[0] != '-' and !(bang != null and item.string[0] == '!'))) return invalid;
        const path = item.string[1..];
        // Only the exact literal and one portable "./" spelling are admitted.
        const spelling = if (std.mem.startsWith(u8, path, "./")) path[2..] else path;
        if (item.string[0] == '!' and std.mem.indexOfScalar(u8, spelling, '*') != null) {
            const pattern = InstalledProjectWildcard.parse(spelling, if (skill) .skill else .prompt) orelse return invalid_path;
            const inherited = try bang.?.inherited();
            if (inherited.len > max) return invalid;
            var matched = false;
            for (inherited) |member| {
                if (!pattern.matches(member)) continue;
                try appendMarkdownDenial(&normalized, &count, member, skill);
                matched = true;
            }
            if (!matched) return invalid;
            continue;
        }
        const literal = if (skill) packages.literalSkillMember(path) catch |err| {
            // Prefer the existing literal-file lane, even for a .md-named
            // directory spelling. Only its old invalid-path case may map
            // a held minus parent to one explicitly retained SKILL.md.
            if (item.string[0] != '-' or bang == null) return err;
            const parent = literalInstalledSkillExclusion(path) catch return err;
            if (!std.mem.eql(u8, spelling, parent) or std.mem.indexOfScalar(u8, parent, '/') == null) return err;
            const inherited = try bang.?.inherited();
            if (inherited.len > max) return invalid;
            const marker = (try installedSkillMarkerParent(inherited, parent)) orelse return err;
            // The loader receives only the exact marker file, never a
            // directory, and detects overlapping denials on that identity.
            try appendMarkdownDenial(&normalized, &count, inherited[marker], skill);
            continue;
        } else try packages.literalPromptMember(path);
        if (!std.mem.eql(u8, spelling, literal)) return invalid;
        if (item.string[0] == '!') {
            // The bounded bang lane requires a slash after normalization.
            // Preserve the old minus behavior for typed bare filenames.
            if (std.mem.indexOfScalar(u8, literal, '/') == null) return invalid;
            const inherited = try bang.?.inherited();
            // Match the already-retained typed allowlist, not the manifest
            // or filesystem. This subtraction can never introduce a member.
            for (inherited) |member| {
                if (std.mem.eql(u8, member, literal)) break;
            } else return invalid;
        }
        try appendMarkdownDenial(&normalized, &count, literal, skill);
    }
    return copyNames(a, normalized[0..count]);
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

const ProjectSourceMatch = struct {
    key: ProjectSourceKey,
    registered_path: ?[]const u8,
};

fn exactProjectRegistration(registered: []const packages.Package, key: []const u8) ?[]const u8 {
    for (registered) |row| {
        if (std.mem.eql(u8, row.path, key)) return row.path;
    }
    return null;
}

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
    return projectRelativeSourceKey(a, cwd, source[2..]);
}

fn projectRelativeSourceKey(a: Allocator, cwd: []const u8, relative: []const u8) !ProjectSourceKey {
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

// Pi's project settings directory is only this exact held lexical identity.
fn isExactHeldProjectSettingsBase(cwd: []const u8, base: []const u8) bool {
    const suffix = std.fs.path.sep_str ++ ".pi";
    return packages.isLiteralLocalRegistryIdentity(cwd) and
        packages.isLiteralLocalRegistryIdentity(base) and
        std.mem.startsWith(u8, base, cwd) and
        std.mem.eql(u8, base[cwd.len..], suffix);
}

fn isHeldPersonalDeltaBase(cwd: []const u8, settings_base: ?[]const u8) bool {
    const base = settings_base orelse return false;
    return isExactHeldProjectSettingsBase(cwd, base);
}

// A project delta retains the original path: grammar. Only the exact held
// project settings base may also spell a retained personal key as a raw
// absolute identity or the existing single-parent CWD-relative spelling.
// All other relative spellings remain forbidden.
fn isPersonalDeltaSource(cwd: []const u8, settings_base: ?[]const u8, source: []const u8) bool {
    if (std.mem.startsWith(u8, source, "path:")) return true;
    return isHeldPersonalDeltaBase(cwd, settings_base) and
        (packages.isLiteralLocalRegistryIdentity(source) or std.mem.startsWith(u8, source, "../") or isWindowsProjectParentSource(source));
}

// A held settings base contributes only a lexical key for exact existing
// registered identities. It is never another resource root or opening path.
fn matchProjectMemberSource(
    a: Allocator,
    cwd: []const u8,
    settings_base: ?[]const u8,
    source: []const u8,
    registered: []const packages.Package,
) !ProjectSourceMatch {
    if (settings_base) |base| {
        // Node's native Windows relative path uses backslashes. Admit one
        // leading parent with an entirely native-separated portable tail at
        // the same exact held .pi base. Convert bytes solely for the
        // incumbent bounded lexical validator/key builder; never resolve it.
        if (isWindowsProjectParentSource(source)) {
            const tail = source[3..];
            if (!isExactHeldProjectSettingsBase(cwd, base) or std.mem.indexOfScalar(u8, tail, '/') != null)
                return error.UnsupportedProjectPackageMemberSource;
            var portable: [std.Io.Dir.max_path_bytes]u8 = undefined;
            if (tail.len > portable.len) return error.UnsupportedProjectPackageMemberSource;
            for (tail, portable[0..tail.len]) |byte, *out| out.* = if (byte == '\\') '/' else byte;
            const key = try projectRelativeSourceKey(a, cwd, portable[0..tail.len]);
            return .{ .key = key, .registered_path = exactProjectRegistration(registered, key.path) };
        }
        // Pi writes CWD-local package paths relative to its .pi settings
        // base. Accept just that one already-held parent spelling: prove
        // the base identity using bytes, then join the portable tail using
        // the existing CWD key builder. Never resolve a parent path.
        if (std.mem.startsWith(u8, source, "../")) {
            if (!isExactHeldProjectSettingsBase(cwd, base)) return error.UnsupportedProjectPackageMemberSource;
            const key = try projectRelativeSourceKey(a, cwd, source[3..]);
            return .{ .key = key, .registered_path = exactProjectRegistration(registered, key.path) };
        }
        // A raw absolute declaration is a key only. It must name one of the
        // already held rows by its exact bytes and never opens that spelling.
        if (packages.isLiteralLocalRegistryIdentity(source)) {
            const key: ProjectSourceKey = .{ .path = source, .requires_registration = true };
            return .{ .key = key, .registered_path = exactProjectRegistration(registered, key.path) };
        }
        // An upstream-generated unmarked native nested child is relative
        // only to the exact held .pi settings base. It has no CWD fallback.
        // Do not reinterpret marked, mixed or additional parent spellings.
        if (isWindowsProjectNestedChildSource(source)) {
            if (!isExactHeldProjectSettingsBase(cwd, base) or std.mem.indexOfScalar(u8, source, '/') != null)
                return error.UnsupportedProjectPackageMemberSource;
            var portable: [std.Io.Dir.max_path_bytes]u8 = undefined;
            if (source.len > portable.len) return error.UnsupportedProjectPackageMemberSource;
            for (source, portable[0..source.len]) |byte, *out| out.* = if (byte == '\\') '/' else byte;
            const key = try projectRelativeSourceKey(a, base, portable[0..source.len]);
            return .{ .key = key, .registered_path = exactProjectRegistration(registered, key.path) };
        }
        // Pi can store a bare single component relative to .pi. This is
        // not a registry display name or the legacy CWD compatibility lane:
        // only the exact existing settings-base row can satisfy this key.
        if (heldProjectSingleSource(source)) {
            if (!isExactHeldProjectSettingsBase(cwd, base)) return error.UnsupportedProjectPackageMemberSource;
            const key = try projectRelativeSourceKey(a, base, source);
            return .{ .key = key, .registered_path = exactProjectRegistration(registered, key.path) };
        }
        if (heldProjectRelativeSource(source)) |relative| {
            var bytes: [std.Io.Dir.max_path_bytes]u8 = undefined;
            var scratch = std.heap.FixedBufferAllocator.init(&bytes);
            const scoped: ?ProjectSourceKey = projectRelativeSourceKey(scratch.allocator(), base, relative) catch |err| switch (err) {
                error.UnsupportedProjectPackageMemberSource => null,
                else => return err,
            };
            if (scoped) |key| if (exactProjectRegistration(registered, key.path)) |path| {
                const selected: ProjectSourceMatch = .{
                    .key = .{ .path = path, .requires_registration = true },
                    .registered_path = path,
                };
                scratch.reset();
                const legacy = projectRelativeSourceKey(scratch.allocator(), cwd, relative) catch |err| switch (err) {
                    error.UnsupportedProjectPackageMemberSource => return selected,
                    else => return err,
                };
                if (exactProjectRegistration(registered, legacy.path)) |other| {
                    if (!std.mem.eql(u8, path, other)) return error.AmbiguousProjectPackageMemberSource;
                }
                return selected;
            };
            // Apply exactly the former CWD compatibility rule to both spellings.
            const key = try projectRelativeSourceKey(a, cwd, relative);
            return .{ .key = key, .registered_path = exactProjectRegistration(registered, key.path) };
        }
    }
    // A unique native CWD registration remains compatible. Returning the
    // original key also preserves each caller's previous unknown-source errors.
    const key = try projectSourceKey(a, cwd, source);
    return .{ .key = key, .registered_path = exactProjectRegistration(registered, key.path) };
}

// A plain project setting is only an assertion about an existing exact row.
// It never contributes a typed member list, changes selection, or opens a path.
// Only the held project path can accept the unmarked relative spelling;
// require a slash-containing portable path rather than a package name, URL,
// namespace, path traversal, or a native separator/case alias.
fn heldProjectRelativeSource(source: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, source, "./")) return source[2..];
    if (std.mem.indexOfScalar(u8, source, '/') == null or !grammar.isPortableRelativePath(source)) return null;
    return source;
}

fn heldProjectSingleSource(source: []const u8) bool {
    return std.mem.indexOfScalar(u8, source, '/') == null and grammar.isPortableRelativePath(source);
}

fn isWindowsProjectParentSource(source: []const u8) bool {
    return builtin.os.tag == .windows and std.mem.startsWith(u8, source, "..\\");
}

// At least one native separator is required for this Windows-only child
// lane. A colon/absolute spelling belongs to the incumbent exact key or
// unsupported-source grammar, never this relative lexical matcher.
fn isWindowsProjectNestedChildSource(source: []const u8) bool {
    return builtin.os.tag == .windows and
        std.mem.indexOfScalar(u8, source, '\\') != null and
        std.mem.indexOfScalar(u8, source, ':') == null and
        !std.fs.path.isAbsolute(source) and !isWindowsProjectParentSource(source);
}

fn isPlainProjectSource(entry: std.json.Value) bool {
    return entry == .string and (std.mem.startsWith(u8, entry.string, "../") or
        isWindowsProjectParentSource(entry.string) or isWindowsProjectNestedChildSource(entry.string) or
        heldProjectSingleSource(entry.string) or heldProjectRelativeSource(entry.string) != null or
        packages.isLiteralLocalRegistryIdentity(entry.string));
}

fn validateHeldPlainProjectSources(
    settings: std.json.Value,
    cwd: []const u8,
    settings_base: ?[]const u8,
    registered: []const packages.Package,
) !void {
    const base = settings_base orelse return;
    if (settings != .object) return;
    const raw = settings.object.get("packages") orelse return;
    if (raw != .array) return;
    for (raw.array.items) |entry| {
        if (isPlainProjectSource(entry)) break;
    } else return; // Preserve the existing typed-only and inactive routes.
    const entries = (try sourceList(settings)).?;
    var seen: [max_sources][]const u8 = undefined;
    var count: usize = 0;
    var bytes: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var scratch = std.heap.FixedBufferAllocator.init(&bytes);
    for (entries) |entry| {
        if (!isPlainProjectSource(entry)) continue;
        scratch.reset();
        const match = try matchProjectMemberSource(scratch.allocator(), cwd, base, entry.string, registered);
        const path = match.registered_path orelse return error.UnregisteredProjectPackageMemberSource;
        for (seen[0..count]) |prior| {
            if (std.mem.eql(u8, prior, path)) return error.DuplicateProjectPackageMemberSource;
        }
        // Borrow the registered identity, never the temporary comparison key.
        seen[count] = path;
        count += 1;
    }
    for (entries) |entry| {
        if (entry != .object) continue;
        if (!entry.object.contains("skills") and !entry.object.contains("prompts") and !entry.object.contains("themes")) continue;
        const source = entry.object.get("source") orelse continue;
        if (source != .string) continue;
        scratch.reset();
        const match = matchProjectMemberSource(scratch.allocator(), cwd, base, source.string, registered) catch |err| switch (err) {
            error.UnsupportedProjectPackageMemberSource => continue,
            else => return err,
        };
        const path = match.registered_path orelse continue;
        for (seen[0..count]) |prior| {
            if (std.mem.eql(u8, prior, path)) return error.DuplicateProjectPackageMemberSource;
        }
    }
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
    return compileProjectPackagePolicyWithPlan(a, settings, cwd, plan.project, plan.user, true, null, plan);
}

pub fn projectPoliciesFromHeldSettings(a: Allocator, scope: *const grammar.ScopeSettings, cwd: []const u8, plan: RegisteredPlan, allow_palettes: bool) !ProjectPackagePolicies {
    return compileProjectPackagePolicyWithPlan(a, scope.parsed.value, cwd, plan.project, plan.user, allow_palettes, scope.base, plan);
}

fn compileProjectPackagePolicies(a: Allocator, settings: std.json.Value, cwd: []const u8, registered: []const packages.Package, retained_personal: ?[]const packages.Package) !ProjectPackagePolicies {
    return compileProjectPackagePolicyProjection(a, settings, cwd, registered, retained_personal, false, null);
}

fn compileProjectPackagePolicyProjection(
    a: Allocator,
    settings: std.json.Value,
    cwd: []const u8,
    registered: []const packages.Package,
    retained_personal: ?[]const packages.Package,
    allow_palettes: bool,
    settings_base: ?[]const u8,
) !ProjectPackagePolicies {
    return compileProjectPackagePolicyWithPlan(a, settings, cwd, registered, retained_personal, allow_palettes, settings_base, null);
}

fn compileProjectPackagePolicyWithPlan(
    a: Allocator,
    settings: std.json.Value,
    cwd: []const u8,
    registered: []const packages.Package,
    retained_personal: ?[]const packages.Package,
    allow_palettes: bool,
    settings_base: ?[]const u8,
    personal_plan: ?RegisteredPlan,
) !ProjectPackagePolicies {
    try validateHeldPlainProjectSources(settings, cwd, settings_base, registered);
    if (registered.len == 0 and (retained_personal == null or !requestsProjectDelta(settings))) return .{};
    const entries = (try sourceList(settings)) orelse return .{};
    var seen: [max_sources][]const u8 = undefined;
    var seen_count: usize = 0;
    var matching: std.ArrayList(ProjectMembers) = .empty;
    var deltas: std.ArrayList(PersonalPackageDelta) = .empty;
    var palette_paths = no_project_palette_paths;
    const held_bang_plan = if (isHeldPersonalDeltaBase(cwd, settings_base)) personal_plan else null;
    for (entries) |entry| {
        if (settings_base != null and isPlainProjectSource(entry)) continue;
        const autoload = if (retained_personal != null and entry == .object) entry.object.get("autoload") else null;
        if (autoload == null and registered.len == 0) continue;
        if (entry != .object) return error.UnsupportedProjectPackageMemberSource;
        const source = entry.object.get("source") orelse return error.UnsupportedProjectPackageMemberSource;
        const skills = entry.object.get("skills");
        const prompts = entry.object.get("prompts");
        const themes = if (allow_palettes and (autoload == null or personal_plan != null)) entry.object.get("themes") else null;
        const fields = 1 + @as(usize, @intFromBool(skills != null)) +
            @as(usize, @intFromBool(prompts != null)) + @as(usize, @intFromBool(themes != null));
        if (autoload) |mode| {
            if (mode != .bool or mode.bool) return error.UnsupportedProjectPackageAutoload;
            if (entry.object.count() != fields + 1) return error.UnsupportedProjectPackageMemberField;
        } else if (fields == 1 or entry.object.count() != fields) return error.UnsupportedProjectPackageMemberField;
        if (source != .string) return error.UnsupportedProjectPackageMemberSource;
        if (autoload != null and !isPersonalDeltaSource(cwd, settings_base, source.string)) return error.UnsupportedProjectPackageMemberSource;
        const selection = try matchProjectMemberSource(a, cwd, settings_base, source.string, registered);
        const selected = selection.key;
        for (seen[0..seen_count]) |prior| {
            if (std.mem.eql(u8, prior, selected.path)) return error.DuplicateProjectPackageMemberSource;
        }
        seen[seen_count] = selected.path;
        seen_count += 1;

        const match = selection.registered_path;
        if (autoload != null) {
            if (match != null) return error.UnsupportedProjectPackageMemberField;
            const retained: ?[]const u8 = for (retained_personal.?) |row| {
                if (std.mem.eql(u8, selected.path, row.path)) break row.path;
            } else null;
            const denied: packages.MemberDenials = .{
                .skills = if (skills) |list| try parseMarkdownDenialsWithBang(a, list, true, personalBangMembers(held_bang_plan, retained, true)) else &.{},
                .prompts = if (prompts) |list| try parseMarkdownDenialsWithBang(a, list, false, personalBangMembers(held_bang_plan, retained, false)) else &.{},
            };
            const personal_path = retained orelse return error.UnboundPersonalPackageDelta;
            if (themes) |value| {
                // Validate the inherited subtract-only selection before
                // either registered resource route can probe package contents.
                const remaining = try subtractPersonalPaletteMembers(a, personal_plan.?, personal_path, value, held_bang_plan != null);
                a.free(remaining);
            }
            try deltas.append(a, .{ .path = personal_path, .denied = denied });
            continue;
        }

        const held_registered = settings_base != null and match != null;
        const filters: packages.MemberFilters = .{
            .skills = if (skills) |list| try parseInstalledProjectMembers(a, list, .skill, held_registered) else null,
            .prompts = if (prompts) |list| try parseInstalledProjectMembers(a, list, .prompt, held_registered) else null,
        };
        if (themes) |value| {
            const validated = try parseInstalledProjectMembers(a, value, .palette, held_registered);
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

/// Inspect the already captured active project policy only to withhold a
/// conventional fallback. Use the same held registry-key matcher, not a
/// filesystem lookup or another settings read, and keep declared policy intact.
pub fn projectHasTypedPaletteFallbackBlock(scope: *const grammar.ScopeSettings, cwd: []const u8, registered: []const packages.Package, canonical: []const u8) bool {
    const settings = scope.parsed.value;
    if (settings != .object) return true;
    const entries = settings.object.get("packages") orelse return false;
    if (entries != .array or entries.array.items.len > max_sources) return true;
    var bytes: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var scratch = std.heap.FixedBufferAllocator.init(&bytes);
    for (entries.array.items) |entry| {
        if (entry != .object) continue;
        if (!entry.object.contains("skills") and !entry.object.contains("prompts") and !entry.object.contains("themes")) continue;
        const source = entry.object.get("source") orelse return true;
        if (source != .string) return true;
        scratch.reset();
        const selection = matchProjectMemberSource(scratch.allocator(), cwd, scope.base, source.string, registered) catch return true;
        if (std.mem.eql(u8, selection.key.path, canonical)) return true;
    }
    return false;
}

const ProjectPaletteRow = struct { path: []const u8, members: []const []const u8 };

pub const ProjectPaletteFilters = struct {
    rows: []const ProjectPaletteRow = &.{},
    personal_rows: []const ProjectPaletteRow = &.{},

    pub fn forPath(self: ProjectPaletteFilters, path: []const u8) ?[]const []const u8 {
        for (self.rows) |row| if (std.mem.eql(u8, path, row.path)) return row.members;
        return null;
    }

    pub fn forPersonalPath(self: ProjectPaletteFilters, plan: RegisteredPlan, path: []const u8) ?[]const []const u8 {
        for (self.personal_rows) |row| if (std.mem.eql(u8, path, row.path)) return row.members;
        return plan.personalPaletteMembers(path);
    }
};

/// A palette projection only. The caller already holds the trusted project's
/// ordinary settings generation and has selected the admitted project rows.
pub fn projectPaletteFiltersFromSettings(a: Allocator, settings: std.json.Value, cwd: []const u8, registered: []const packages.Package) !ProjectPaletteFilters {
    return compileProjectPaletteFilters(a, settings, cwd, null, registered);
}

pub fn projectPaletteFiltersFromHeldSettings(a: Allocator, scope: *const grammar.ScopeSettings, cwd: []const u8, registered: []const packages.Package) !ProjectPaletteFilters {
    return compileProjectPaletteFilters(a, scope.parsed.value, cwd, scope.base, registered);
}

pub fn projectPaletteFiltersFromPlan(a: Allocator, settings: std.json.Value, cwd: []const u8, plan: RegisteredPlan) !ProjectPaletteFilters {
    return projectPaletteFilterProjection(a, settings, cwd, null, plan.project, plan);
}

pub fn projectPaletteFiltersFromHeldPlan(a: Allocator, scope: *const grammar.ScopeSettings, cwd: []const u8, plan: RegisteredPlan) !ProjectPaletteFilters {
    return projectPaletteFilterProjection(a, scope.parsed.value, cwd, scope.base, plan.project, plan);
}

fn compileProjectPaletteFilters(a: Allocator, settings: std.json.Value, cwd: []const u8, settings_base: ?[]const u8, registered: []const packages.Package) !ProjectPaletteFilters {
    return projectPaletteFilterProjection(a, settings, cwd, settings_base, registered, null);
}

fn projectPaletteFilterProjection(a: Allocator, settings: std.json.Value, cwd: []const u8, settings_base: ?[]const u8, registered: []const packages.Package, personal_plan: ?RegisteredPlan) !ProjectPaletteFilters {
    try validateHeldPlainProjectSources(settings, cwd, settings_base, registered);
    if ((registered.len == 0 and personal_plan == null) or settings != .object) return .{};
    const entries = settings.object.get("packages") orelse return .{};
    if (entries != .array) return .{};
    if (registered.len == 0) {
        for (entries.array.items) |entry| {
            if (entry == .object and entry.object.contains("themes") and entry.object.contains("autoload")) break;
        } else return .{};
    }
    for (entries.array.items) |entry| {
        if (entry == .object and entry.object.contains("themes")) break;
    } else return .{};
    if (entries.array.items.len > max_sources) return error.InvalidPackageSelectionList;

    var rows: std.ArrayList(ProjectPaletteRow) = .empty;
    var personal_rows: std.ArrayList(ProjectPaletteRow) = .empty;
    for (entries.array.items) |entry| {
        if (entry != .object) continue;
        const themes = entry.object.get("themes") orelse continue;
        const autoload = if (personal_plan != null) entry.object.get("autoload") else null;
        if (registered.len == 0 and autoload == null) continue;
        const source = entry.object.get("source") orelse return error.UnsupportedProjectPackageMemberSource;
        const fields = 2 + @as(usize, @intFromBool(entry.object.contains("skills"))) +
            @as(usize, @intFromBool(entry.object.contains("prompts")));
        if (autoload) |mode| {
            if (mode != .bool or mode.bool) return error.UnsupportedProjectPackageAutoload;
            if (entry.object.count() != fields + 1) return error.UnsupportedProjectPackageMemberField;
        } else if (entry.object.count() != fields) return error.UnsupportedProjectPackageMemberField;
        if (source != .string) return error.UnsupportedProjectPackageMemberSource;
        if (autoload != null and !isPersonalDeltaSource(cwd, settings_base, source.string)) return error.UnsupportedProjectPackageMemberSource;
        const selection = try matchProjectMemberSource(a, cwd, settings_base, source.string, registered);
        const key = selection.key;
        if (autoload != null) {
            const plan = personal_plan.?;
            for (personal_rows.items) |row| {
                if (std.mem.eql(u8, key.path, row.path)) return error.DuplicateProjectPackageMemberSource;
            }
            const members = try subtractPersonalPaletteMembers(a, plan, key.path, themes, isHeldPersonalDeltaBase(cwd, settings_base));
            const selected = for (plan.user) |row| {
                if (std.mem.eql(u8, key.path, row.path)) break row.path;
            } else unreachable; // Verified by subtractPersonalPaletteMembers.
            try personal_rows.append(a, .{ .path = selected, .members = members });
            continue;
        }
        const selected = selection.registered_path orelse return error.UnregisteredProjectPackageMemberSource;
        for (rows.items) |row| {
            if (std.mem.eql(u8, selected, row.path)) return error.DuplicateProjectPackageMemberSource;
        }
        try rows.append(a, .{ .path = selected, .members = try parseInstalledProjectMembers(a, themes, .palette, settings_base != null) });
    }
    return .{ .rows = try rows.toOwnedSlice(a), .personal_rows = try personal_rows.toOwnedSlice(a) };
}

// Build only a comparison key for an already captured owner's registered
// sibling. The held profile's canonical spelling is the sole basis for
// one lexical parent; no path is resolved, enumerated, or opened here.
fn heldPersonalSiblingKey(a: Allocator, profile: []const u8, source: []const u8) ![]const u8 {
    if (!packages.isLiteralLocalRegistryIdentity(profile) or
        (builtin.os.tag == .windows and std.mem.indexOfScalar(u8, profile, '/') != null))
        return error.UnsupportedPackageSelectionSource;
    const parent = std.fs.path.dirname(profile) orelse return error.UnsupportedPackageSelectionSource;
    if (!packages.isLiteralLocalRegistryIdentity(parent)) return error.UnsupportedPackageSelectionSource;
    var portable: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const relative = if (isWindowsProjectParentSource(source)) tail: {
        const raw = source[3..];
        if (raw.len > portable.len or std.mem.indexOfScalar(u8, raw, '/') != null) return error.UnsupportedPackageSelectionSource;
        for (raw, portable[0..raw.len]) |byte, *out| out.* = if (byte == '\\') '/' else byte;
        break :tail portable[0..raw.len];
    } else if (std.mem.startsWith(u8, source, "../")) source[3..] else return error.UnsupportedPackageSelectionSource;
    if (!grammar.isPortableRelativePath(relative)) return error.UnsupportedPackageSelectionSource;
    const first = relative[0 .. std.mem.indexOfScalar(u8, relative, '/') orelse relative.len];
    // A generated sibling key may not reenter the same profile directory.
    // On Windows conservatively refuse a folded basename too; this is
    // only a refusal guard, never a case-folded registry comparison.
    const profile_name = std.fs.path.basename(profile);
    const reentry = if (builtin.os.tag == .windows) std.ascii.eqlIgnoreCase(first, profile_name) else std.mem.eql(u8, first, profile_name);
    if (reentry) return error.UnsupportedPackageSelectionSource;
    const key = projectRelativeSourceKey(a, parent, relative) catch |err| switch (err) {
        error.UnsupportedProjectPackageMemberSource => return error.UnsupportedPackageSelectionSource,
        else => return err,
    };
    return key.path;
}

fn heldPersonalChildKey(a: Allocator, profile: []const u8, source: []const u8) ![]const u8 {
    // Pi writes descendants relative to the held agentDir. Only an unmarked
    // nested path can participate: never interpret a package name or probe
    // a root to find a possible match.
    var portable: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const relative = if (isWindowsProjectNestedChildSource(source)) normalized: {
        if (source.len > portable.len or std.mem.indexOfScalar(u8, source, '/') != null)
            return error.UnsupportedPackageSelectionSource;
        for (source, portable[0..source.len]) |c, *out| out.* = if (c == '\\') '/' else c;
        break :normalized portable[0..source.len];
    } else source;
    if (std.mem.indexOfScalar(u8, relative, '/') == null) return error.UnsupportedPackageSelectionSource;
    const key = projectRelativeSourceKey(a, profile, relative) catch |err| switch (err) {
        error.UnsupportedProjectPackageMemberSource => return error.UnsupportedPackageSelectionSource,
        else => return err,
    };
    return key.path;
}

fn parseWithMembers(a: Allocator, declared: []const std.json.Value, profile: ?[]const u8, held_sibling: bool) !Policy {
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
        const explicit_exact = obj and fields > 1 and std.mem.startsWith(u8, source.string, exact_profile_prefix);
        // A sibling still requires explicit Markdown categories. Omitting
        // themes can load only literal manifest palettes: the two typed
        // Markdown lists (even empty) prohibit conventional palette discovery.
        const held_typed = held_sibling and obj and raw_skills != null and raw_prompts != null;
        const sibling = held_typed and (std.mem.startsWith(u8, source.string, "../") or isWindowsProjectParentSource(source.string));
        const child = held_typed and !explicit_exact and !sibling and !std.mem.startsWith(u8, source.string, "./");
        const exact = explicit_exact or sibling or child;
        const path = blk: {
            if (explicit_exact) {
                const identity = source.string[exact_profile_prefix.len..];
                if (!packages.isLiteralLocalRegistryIdentity(identity)) return error.UnsupportedPackageSelectionSource;
                break :blk try a.dupe(u8, identity);
            }
            if (sibling) break :blk try heldPersonalSiblingKey(a, profile orelse return error.InvalidPackageSelectionBase, source.string);
            if (child) break :blk try heldPersonalChildKey(a, profile orelse return error.InvalidPackageSelectionBase, source.string);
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

test "plain project package sources assert exact held identities without member projection" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = fixture_base;
    const base = cwd ++ std.fs.path.sep_str ++ ".pi";
    const held: packages.Package = .{ .name = "held-plain", .path = base ++ std.fs.path.sep_str ++ "plain-bundle" };
    const legacy: packages.Package = .{ .name = "legacy-plain", .path = cwd ++ std.fs.path.sep_str ++ "plain-bundle" };
    const unrelated: packages.Package = .{ .name = "unrelated-plain", .path = cwd ++ std.fs.path.sep_str ++ "ordinary" };
    const selected = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"packages\":[\"./plain-bundle\"]}", .{});
    const Fixture = struct {
        fn assertPlain(alloc: Allocator, settings: std.json.Value, work: []const u8, scope: []const u8, rows: []const packages.Package) !void {
            const policy = try compileProjectPackagePolicyProjection(alloc, settings, work, rows, null, true, scope);
            try t.expectEqual(@as(usize, 0), policy.installed.len);
            try t.expectEqual(@as(usize, 0), policy.personal.len);
            const palettes = try compileProjectPaletteFilters(alloc, settings, work, scope, rows);
            try t.expectEqual(@as(usize, 0), palettes.rows.len);
            try t.expectEqual(@as(usize, 0), palettes.personal_rows.len);
            for (rows) |row| try t.expect(!policy.hasPaletteMembers(row.path));
        }

        fn refuse(alloc: Allocator, failure: anyerror, settings: std.json.Value, work: []const u8, scope: []const u8, rows: []const packages.Package) !void {
            try t.expectError(failure, compileProjectPackagePolicyProjection(alloc, settings, work, rows, null, false, scope));
            try t.expectError(failure, compileProjectPackagePolicyProjection(alloc, settings, work, rows, null, true, scope));
            try t.expectError(failure, compileProjectPaletteFilters(alloc, settings, work, scope, rows));
        }
    };
    try Fixture.assertPlain(a, selected, cwd, base, &.{ held, unrelated });
    try Fixture.assertPlain(a, selected, cwd, base, &.{ legacy, unrelated });
    var disabled = held;
    disabled.skills_enabled = false;
    disabled.prompts_enabled = false;
    try Fixture.assertPlain(a, selected, cwd, base, &.{disabled});
    for ([_][]const packages.Package{ &.{ held, legacy }, &.{ legacy, held } }) |rows| {
        try Fixture.refuse(a, error.AmbiguousProjectPackageMemberSource, selected, cwd, base, rows);
    }
    try Fixture.refuse(a, error.UnregisteredProjectPackageMemberSource, selected, cwd, base, &.{unrelated});
    try Fixture.refuse(a, error.UnregisteredProjectPackageMemberSource, selected, cwd, base, &.{});
    const repeated = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"packages\":[\"./plain-bundle\",\"./plain-bundle\"]}", .{});
    try Fixture.refuse(a, error.DuplicateProjectPackageMemberSource, repeated, cwd, base, &.{held});
    const key = try std.fmt.allocPrint(a, "path:{s}", .{held.path});
    for ([_][]const u8{ "./plain-bundle", key }) |source| {
        // Markdown-only typed members must still participate in duplicate
        // identity checks when only the palette route is enabled.
        const typed = try std.json.Stringify.valueAlloc(a, .{ .source = source, .prompts = [_][]const u8{"prompts/picked.md"} }, .{});
        for ([_][]const u8{
            try std.fmt.allocPrint(a, "{{\"packages\":[\"./plain-bundle\",{s}]}}", .{typed}),
            try std.fmt.allocPrint(a, "{{\"packages\":[{s},\"./plain-bundle\"]}}", .{typed}),
        }) |raw| {
            const mixed = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
            try Fixture.refuse(a, error.DuplicateProjectPackageMemberSource, mixed, cwd, base, &.{held});
        }
    }
    const other_key = try std.fmt.allocPrint(a, "path:{s}", .{unrelated.path});
    const other = try std.json.Stringify.valueAlloc(a, .{
        .source = other_key,
        .prompts = [_][]const u8{"prompts/other.md"},
        .themes = [_][]const u8{"palettes/other.json"},
    }, .{});
    const mixed_raw = try std.fmt.allocPrint(a, "{{\"packages\":[\"./plain-bundle\",{s}]}}", .{other});
    const mixed = try std.json.parseFromSliceLeaky(std.json.Value, a, mixed_raw, .{});
    const policy = try compileProjectPackagePolicyProjection(a, mixed, cwd, &.{ held, unrelated }, null, true, base);
    try t.expect(projectMemberFilters(policy.installed, held.path) == null);
    try t.expectEqualStrings("prompts/other.md", projectMemberFilters(policy.installed, unrelated.path).?.prompts.?[0]);
    try t.expect(!policy.hasPaletteMembers(held.path) and policy.hasPaletteMembers(unrelated.path));
    const palettes = try compileProjectPaletteFilters(a, mixed, cwd, base, &.{ held, unrelated });
    try t.expect(palettes.forPath(held.path) == null);
    try t.expectEqualStrings("palettes/other.json", palettes.forPath(unrelated.path).?[0]);
    const unsafe = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"packages\":[\"./vendor/../plain-bundle\"]}", .{});
    try Fixture.refuse(a, error.UnsupportedProjectPackageMemberSource, unsafe, cwd, base, &.{held});
    // The non-held compatibility API must retain its old result.
    try t.expectError(error.UnsupportedProjectPackageMemberSource, projectMembersFromSettings(a, selected, cwd, &.{held}));
    try t.expectEqual(@as(usize, 0), (try projectPaletteFiltersFromSettings(a, selected, cwd, &.{held})).rows.len);
}

test "held project raw absolute and portable nested aliases narrow only exact registered rows" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = fixture_base;
    const base = cwd ++ std.fs.path.sep_str ++ ".pi";
    const suffix = std.fs.path.sep_str ++ "vendor" ++ std.fs.path.sep_str ++ "bound";
    const held: packages.Package = .{ .name = "held alias", .path = base ++ suffix };
    const legacy: packages.Package = .{ .name = "legacy alias", .path = cwd ++ suffix };
    const other: packages.Package = .{ .name = "other alias", .path = cwd ++ std.fs.path.sep_str ++ "other" ++ std.fs.path.sep_str ++ "bound" };
    const unknown = base ++ std.fs.path.sep_str ++ "vendor" ++ std.fs.path.sep_str ++ "unregistered";
    const aliases = [_][]const u8{ "./vendor/bound", "vendor/bound" };
    const typed_key = try std.fmt.allocPrint(a, "path:{s}", .{held.path});
    const Fixture = struct {
        fn typed(alloc: Allocator, source: []const u8) ![]const u8 {
            return std.json.Stringify.valueAlloc(alloc, .{
                .source = source,
                .prompts = [_][]const u8{"prompts/keep.md"},
                .themes = [_][]const u8{"themes/keep.json"},
            }, .{});
        }

        fn plain(alloc: Allocator, source: []const u8) ![]const u8 {
            return std.json.Stringify.valueAlloc(alloc, source, .{});
        }

        fn settings(alloc: Allocator, entries: []const []const u8) !std.json.Value {
            const contents = try std.mem.join(alloc, ",", entries);
            const raw = try std.fmt.allocPrint(alloc, "{{\"packages\":[{s}]}}", .{contents});
            return std.json.parseFromSliceLeaky(std.json.Value, alloc, raw, .{});
        }

        fn check(alloc: Allocator, raw: []const u8, work: []const u8, scope: []const u8, rows: []const packages.Package, expected: []const u8) !void {
            const value = try settings(alloc, &.{raw});
            const policy = try compileProjectPackagePolicyProjection(alloc, value, work, rows, null, true, scope);
            try t.expectEqual(@as(usize, 1), policy.installed.len);
            try t.expectEqualStrings(expected, policy.installed[0].path);
            try t.expectEqualStrings("prompts/keep.md", policy.installed[0].filters.prompts.?[0]);
            try t.expect(policy.hasPaletteMembers(expected));
            const palettes = try compileProjectPaletteFilters(alloc, value, work, scope, rows);
            try t.expectEqual(@as(usize, 1), palettes.rows.len);
            try t.expectEqualStrings(expected, palettes.rows[0].path);
            try t.expectEqualStrings("themes/keep.json", palettes.forPath(expected).?[0]);
        }

        fn assertPlain(alloc: Allocator, raw: []const u8, work: []const u8, scope: []const u8, rows: []const packages.Package) !void {
            const value = try settings(alloc, &.{raw});
            const policy = try compileProjectPackagePolicyProjection(alloc, value, work, rows, null, true, scope);
            try t.expectEqual(@as(usize, 0), policy.installed.len);
            try t.expectEqual(@as(usize, 0), policy.personal.len);
            const palettes = try compileProjectPaletteFilters(alloc, value, work, scope, rows);
            try t.expectEqual(@as(usize, 0), palettes.rows.len);
            for (rows) |row| try t.expect(!policy.hasPaletteMembers(row.path));
        }

        fn refuse(alloc: Allocator, value: std.json.Value, work: []const u8, scope: []const u8, rows: []const packages.Package, failure: anyerror) !void {
            try t.expectError(failure, compileProjectPackagePolicyProjection(alloc, value, work, rows, null, true, scope));
            try t.expectError(failure, compileProjectPaletteFilters(alloc, value, work, scope, rows));
        }
    };

    for (aliases) |spelling| {
        const typed = try Fixture.typed(a, spelling);
        const plain = try Fixture.plain(a, spelling);
        try Fixture.check(a, typed, cwd, base, &.{ held, other }, held.path);
        try Fixture.check(a, typed, cwd, base, &.{ legacy, other }, legacy.path);
        try Fixture.assertPlain(a, plain, cwd, base, &.{ held, other });
        try Fixture.assertPlain(a, plain, cwd, base, &.{ legacy, other });
        for ([_][]const packages.Package{ &.{ held, legacy }, &.{ legacy, held } }) |rows| {
            try Fixture.refuse(a, try Fixture.settings(a, &.{typed}), cwd, base, rows, error.AmbiguousProjectPackageMemberSource);
            try Fixture.refuse(a, try Fixture.settings(a, &.{plain}), cwd, base, rows, error.AmbiguousProjectPackageMemberSource);
        }
    }
    const typed_abs = try Fixture.typed(a, held.path);
    const plain_abs = try Fixture.plain(a, held.path);
    try Fixture.check(a, typed_abs, cwd, base, &.{ legacy, held, other }, held.path);
    try Fixture.check(a, try Fixture.typed(a, legacy.path), cwd, base, &.{ legacy, held, other }, legacy.path);
    try Fixture.assertPlain(a, plain_abs, cwd, base, &.{ legacy, held, other });
    var disabled = held;
    disabled.skills_enabled = false;
    disabled.prompts_enabled = false;
    try Fixture.assertPlain(a, plain_abs, cwd, base, &.{disabled});

    const raw_nested = try Fixture.typed(a, aliases[1]);
    const marked_nested = try Fixture.typed(a, aliases[0]);
    const plain_nested = try Fixture.plain(a, aliases[1]);
    for ([_][2][]const u8{
        .{ typed_abs, raw_nested },
        .{ raw_nested, typed_abs },
        .{ raw_nested, marked_nested },
        .{ typed_abs, try Fixture.typed(a, typed_key) },
        .{ plain_abs, raw_nested },
        .{ raw_nested, plain_abs },
        .{ plain_nested, plain_abs },
    }) |pair| {
        // The all-category planner catches even cross-projection duplicates
        // before any registered member or manifest is admitted.
        try Fixture.refuse(a, try Fixture.settings(a, &pair), cwd, base, &.{held}, error.DuplicateProjectPackageMemberSource);
    }

    for ([_][]const u8{ unknown, "bound", "vendor/unregistered", base ++ std.fs.path.sep_str ++ "vendor" ++ std.fs.path.sep_str ++ "Bound" }) |spelling| {
        try Fixture.refuse(a, try Fixture.settings(a, &.{try Fixture.typed(a, spelling)}), cwd, base, &.{held}, error.UnregisteredProjectPackageMemberSource);
        try Fixture.refuse(a, try Fixture.settings(a, &.{try Fixture.plain(a, spelling)}), cwd, base, &.{held}, error.UnregisteredProjectPackageMemberSource);
    }
    for ([_][]const u8{ "vendor/../bound", "vendor//bound", "vendor/*", "https://example.invalid/vendor/bound", base ++ std.fs.path.sep_str ++ ".." ++ suffix }) |spelling| {
        try Fixture.refuse(a, try Fixture.settings(a, &.{try Fixture.typed(a, spelling)}), cwd, base, &.{held}, error.UnsupportedProjectPackageMemberSource);
    }
    // Previously unheld routes and exact stored spellings remain unchanged.
    // The separately admitted held raw personal delta is subtract-only.
    for ([_][]const u8{ typed_abs, raw_nested }) |raw| {
        const value = try Fixture.settings(a, &.{raw});
        try t.expectError(error.UnsupportedProjectPackageMemberSource, compileProjectPackagePolicyProjection(a, value, cwd, &.{held}, null, true, null));
        try t.expectError(error.UnsupportedProjectPackageMemberSource, compileProjectPaletteFilters(a, value, cwd, null, &.{held}));
    }
    const personal_delta = try std.json.Stringify.valueAlloc(a, .{ .source = held.path, .autoload = false, .prompts = [_][]const u8{"-prompts/keep.md"} }, .{});
    const delta_value = try Fixture.settings(a, &.{personal_delta});
    const retained_delta = try compileProjectPackagePolicyProjection(a, delta_value, cwd, &.{}, &.{held}, true, base);
    try t.expectEqual(@as(usize, 0), retained_delta.installed.len);
    try t.expectEqual(@as(usize, 1), retained_delta.personal.len);
    try t.expectEqualStrings(held.path, retained_delta.personal[0].path);
    const denials = retained_delta.personalDenials(held.path);
    try t.expectEqual(@as(usize, 0), denials.skills.len);
    try t.expectEqual(@as(usize, 1), denials.prompts.len);
    try t.expectEqualStrings("prompts/keep.md", denials.prompts[0]);
    try t.expect(!retained_delta.hasPaletteMembers(held.path));

    // Exercise the palette projection with a theme-bearing raw delta; an
    // absent themes field would not exercise its source admission boundary.
    const palette_members = [_][]const u8{ "themes/drop.json", "themes/keep.json" };
    const personal_plan: RegisteredPlan = .{
        .user = &.{held},
        .personal_filters = &.{.{ .path = held.path, .members = &palette_members, .exact_registry_path = true }},
    };
    const palette_delta = try std.json.Stringify.valueAlloc(a, .{ .source = held.path, .autoload = false, .themes = [_][]const u8{"-themes/drop.json"} }, .{});
    const palette_value = try Fixture.settings(a, &.{palette_delta});
    const projected = try projectPaletteFilterProjection(a, palette_value, cwd, base, &.{}, personal_plan);
    try t.expectEqual(@as(usize, 0), projected.rows.len);
    try t.expectEqual(@as(usize, 1), projected.personal_rows.len);
    try t.expectEqualStrings(held.path, projected.personal_rows[0].path);
    try t.expectEqual(@as(usize, 1), projected.forPersonalPath(personal_plan, held.path).?.len);
    try t.expectEqualStrings("themes/keep.json", projected.forPersonalPath(personal_plan, held.path).?[0]);
    for ([_]?[]const u8{ null, cwd, base ++ "-other" }) |wrong_base| {
        try t.expectError(error.UnsupportedProjectPackageMemberSource, compileProjectPackagePolicyProjection(a, delta_value, cwd, &.{}, &.{held}, true, wrong_base));
        try t.expectError(error.UnsupportedProjectPackageMemberSource, projectPaletteFilterProjection(a, palette_value, cwd, wrong_base, &.{}, personal_plan));
    }
    if (comptime builtin.os.tag == .windows) {
        // Native nested child now has its own exact held row lane.
        const native_child = try Fixture.typed(a, "vendor\\bound");
        try Fixture.check(a, native_child, cwd, base, &.{ held, legacy }, held.path);
        try Fixture.assertPlain(a, try Fixture.plain(a, "vendor\\bound"), cwd, base, &.{held});
        const alternate = base ++ "\\vendor/bound";
        try Fixture.refuse(a, try Fixture.settings(a, &.{try Fixture.typed(a, alternate)}), cwd, base, &.{held}, error.UnregisteredProjectPackageMemberSource);
    } else {
        try Fixture.refuse(a, try Fixture.settings(a, &.{try Fixture.typed(a, "vendor\\bound")}), cwd, base, &.{held}, error.UnsupportedProjectPackageMemberSource);
    }
}
test "held project single parent migration matches only the exact registered CWD row" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = fixture_base;
    const base = cwd ++ std.fs.path.sep_str ++ ".pi";
    const suffix = std.fs.path.sep_str ++ "vendor" ++ std.fs.path.sep_str ++ "bundle";
    const cwd_row: packages.Package = .{ .name = "cwd fixture", .path = cwd ++ suffix };
    const held_row: packages.Package = .{ .name = "held fixture", .path = base ++ suffix };
    const single: packages.Package = .{ .name = "single fixture", .path = cwd ++ std.fs.path.sep_str ++ "single" };
    const migration = "../vendor/bundle";
    const Fixture = struct {
        fn typed(alloc: Allocator, source: []const u8) ![]const u8 {
            return std.json.Stringify.valueAlloc(alloc, .{
                .source = source,
                .prompts = [_][]const u8{"prompts/pick.md"},
                .themes = [_][]const u8{"palettes/pick.json"},
            }, .{});
        }

        fn plain(alloc: Allocator, source: []const u8) ![]const u8 {
            return std.json.Stringify.valueAlloc(alloc, source, .{});
        }

        fn settings(alloc: Allocator, entries: []const []const u8) !std.json.Value {
            const contents = try std.mem.join(alloc, ",", entries);
            const raw = try std.fmt.allocPrint(alloc, "{{\"packages\":[{s}]}}", .{contents});
            return std.json.parseFromSliceLeaky(std.json.Value, alloc, raw, .{});
        }

        fn check(alloc: Allocator, value: std.json.Value, work: []const u8, scope: []const u8, rows: []const packages.Package, expected: []const u8) !void {
            const policy = try compileProjectPackagePolicyProjection(alloc, value, work, rows, null, true, scope);
            try t.expectEqual(@as(usize, 1), policy.installed.len);
            try t.expectEqualStrings(expected, policy.installed[0].path);
            try t.expectEqualStrings("prompts/pick.md", policy.installed[0].filters.prompts.?[0]);
            try t.expect(policy.hasPaletteMembers(expected));
            const palettes = try compileProjectPaletteFilters(alloc, value, work, scope, rows);
            try t.expectEqual(@as(usize, 1), palettes.rows.len);
            try t.expectEqualStrings(expected, palettes.rows[0].path);
            try t.expectEqualStrings("palettes/pick.json", palettes.forPath(expected).?[0]);
        }

        fn assertPlain(alloc: Allocator, value: std.json.Value, work: []const u8, scope: []const u8, rows: []const packages.Package) !void {
            const policy = try compileProjectPackagePolicyProjection(alloc, value, work, rows, null, true, scope);
            try t.expectEqual(@as(usize, 0), policy.installed.len);
            try t.expectEqual(@as(usize, 0), policy.personal.len);
            const palettes = try compileProjectPaletteFilters(alloc, value, work, scope, rows);
            try t.expectEqual(@as(usize, 0), palettes.rows.len);
            for (rows) |row| try t.expect(!policy.hasPaletteMembers(row.path));
        }

        fn refuse(alloc: Allocator, value: std.json.Value, work: []const u8, scope: []const u8, rows: []const packages.Package, failure: anyerror) !void {
            try t.expectError(failure, compileProjectPackagePolicyProjection(alloc, value, work, rows, null, true, scope));
            try t.expectError(failure, compileProjectPaletteFilters(alloc, value, work, scope, rows));
        }
    };

    const typed_raw = try Fixture.typed(a, migration);
    const plain_raw = try Fixture.plain(a, migration);
    const typed = try Fixture.settings(a, &.{typed_raw});
    const plain = try Fixture.settings(a, &.{plain_raw});
    try Fixture.check(a, typed, cwd, base, &.{cwd_row}, cwd_row.path);
    try Fixture.check(a, try Fixture.settings(a, &.{try Fixture.typed(a, "../single")}), cwd, base, &.{single}, single.path);
    try Fixture.assertPlain(a, plain, cwd, base, &.{cwd_row});
    var disabled = cwd_row;
    disabled.skills_enabled = false;
    disabled.prompts_enabled = false;
    try Fixture.assertPlain(a, plain, cwd, base, &.{disabled});

    // The explicit, proven parent spelling is only the CWD key, not the
    // same relative name at the settings base. The original relative
    // compatibility spelling retains the existing ambiguity refusal.
    for ([_][]const packages.Package{ &.{ cwd_row, held_row }, &.{ held_row, cwd_row } }) |rows| {
        try Fixture.check(a, typed, cwd, base, rows, cwd_row.path);
        try Fixture.assertPlain(a, plain, cwd, base, rows);
        const old = try Fixture.settings(a, &.{try Fixture.typed(a, "./vendor/bundle")});
        try Fixture.refuse(a, old, cwd, base, rows, error.AmbiguousProjectPackageMemberSource);
    }
    try Fixture.refuse(a, typed, cwd, base, &.{held_row}, error.UnregisteredProjectPackageMemberSource);
    try Fixture.refuse(a, plain, cwd, base, &.{held_row}, error.UnregisteredProjectPackageMemberSource);
    try Fixture.refuse(a, plain, cwd, base, &.{}, error.UnregisteredProjectPackageMemberSource);

    for ([_][]const u8{ cwd, cwd ++ std.fs.path.sep_str ++ ".pI", cwd ++ std.fs.path.sep_str ++ "another" ++ std.fs.path.sep_str ++ ".pi", base ++ std.fs.path.sep_str }) |wrong_base| {
        try Fixture.refuse(a, typed, cwd, wrong_base, &.{cwd_row}, error.UnsupportedProjectPackageMemberSource);
        try Fixture.refuse(a, plain, cwd, wrong_base, &.{cwd_row}, error.UnsupportedProjectPackageMemberSource);
    }
    for ([_][]const u8{ "../", "../../vendor/bundle", ".././vendor/bundle", "../vendor/../bundle", "../vendor//bundle", "../vendor/bundle/", "../vendor\\bundle", "../vendor/*", "../NUL.md" }) |bad| {
        try Fixture.refuse(a, try Fixture.settings(a, &.{try Fixture.typed(a, bad)}), cwd, base, &.{cwd_row}, error.UnsupportedProjectPackageMemberSource);
        try Fixture.refuse(a, try Fixture.settings(a, &.{try Fixture.plain(a, bad)}), cwd, base, &.{cwd_row}, error.UnsupportedProjectPackageMemberSource);
    }
    const exact = try std.fmt.allocPrint(a, "path:{s}", .{cwd_row.path});
    for ([_][2][]const u8{
        .{ typed_raw, try Fixture.typed(a, cwd_row.path) },
        .{ typed_raw, try Fixture.typed(a, exact) },
        .{ try Fixture.typed(a, "./vendor/bundle"), typed_raw },
        .{ typed_raw, try Fixture.plain(a, cwd_row.path) },
        .{ plain_raw, try Fixture.typed(a, exact) },
        .{ try Fixture.plain(a, "vendor/bundle"), plain_raw },
    }) |pair| {
        try Fixture.refuse(a, try Fixture.settings(a, &pair), cwd, base, &.{cwd_row}, error.DuplicateProjectPackageMemberSource);
    }
    const unmatched = try Fixture.settings(a, &.{try Fixture.typed(a, "../vendor/unmatched")});
    try Fixture.refuse(a, unmatched, cwd, base, &.{cwd_row}, error.UnregisteredProjectPackageMemberSource);
    const delta = try std.json.Stringify.valueAlloc(a, .{ .source = migration, .autoload = false, .prompts = [_][]const u8{"-prompts/pick.md"} }, .{});
    const delta_value = try Fixture.settings(a, &.{delta});
    const personal_delta = try compileProjectPackagePolicyProjection(a, delta_value, cwd, &.{}, &.{cwd_row}, true, base);
    try t.expectEqual(@as(usize, 0), personal_delta.installed.len);
    try t.expectEqual(@as(usize, 1), personal_delta.personal.len);
    try t.expectEqualStrings(cwd_row.path, personal_delta.personal[0].path);
    try t.expectEqual(@as(usize, 1), personal_delta.personalDenials(cwd_row.path).prompts.len);
    try t.expectEqualStrings("prompts/pick.md", personal_delta.personalDenials(cwd_row.path).prompts[0]);
    try t.expectError(error.UnsupportedProjectPackageMemberSource, compileProjectPackagePolicyProjection(a, delta_value, cwd, &.{}, &.{cwd_row}, true, null));
    try t.expectError(error.UnsupportedProjectPackageMemberSource, compileProjectPackagePolicyProjection(a, delta_value, cwd, &.{}, &.{cwd_row}, true, cwd));
    // No unheld or personal settings parser receives the new spelling.
    try t.expectError(error.UnsupportedProjectPackageMemberSource, compileProjectPackagePolicyProjection(a, typed, cwd, &.{cwd_row}, null, true, null));
    try t.expectError(error.UnsupportedProjectPackageMemberSource, compileProjectPaletteFilters(a, typed, cwd, null, &.{cwd_row}));
    try t.expectError(error.UnsupportedPackageSelectionSource, parse(a, "{\"packages\":[\"../vendor/bundle\"]}", base));
}
test "held project bare single component needs the exact settings row without CWD fallback" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = fixture_base;
    const base = cwd ++ std.fs.path.sep_str ++ ".pi";
    const source = "one-bundle";
    const held: packages.Package = .{ .name = "held fixture", .path = base ++ std.fs.path.sep_str ++ source };
    const legacy: packages.Package = .{ .name = "legacy fixture", .path = cwd ++ std.fs.path.sep_str ++ source };
    const same_name: packages.Package = .{ .name = source, .path = base ++ std.fs.path.sep_str ++ "different" };
    const Fixture = struct {
        fn typed(alloc: Allocator, value: []const u8) ![]const u8 {
            return std.json.Stringify.valueAlloc(alloc, .{
                .source = value,
                .prompts = [_][]const u8{"prompts/pick.md"},
                .themes = [_][]const u8{"palettes/pick.json"},
            }, .{});
        }

        fn plain(alloc: Allocator, value: []const u8) ![]const u8 {
            return std.json.Stringify.valueAlloc(alloc, value, .{});
        }

        fn settings(alloc: Allocator, entries: []const []const u8) !std.json.Value {
            const joined = try std.mem.join(alloc, ",", entries);
            const raw = try std.fmt.allocPrint(alloc, "{{\"packages\":[{s}]}}", .{joined});
            return std.json.parseFromSliceLeaky(std.json.Value, alloc, raw, .{});
        }

        fn check(alloc: Allocator, settings_value: std.json.Value, work: []const u8, scope: []const u8, rows: []const packages.Package, expected: []const u8) !void {
            const policy = try compileProjectPackagePolicyProjection(alloc, settings_value, work, rows, null, true, scope);
            try t.expectEqual(@as(usize, 1), policy.installed.len);
            try t.expectEqualStrings(expected, policy.installed[0].path);
            try t.expectEqualStrings("prompts/pick.md", policy.installed[0].filters.prompts.?[0]);
            try t.expect(policy.hasPaletteMembers(expected));
            const palettes = try compileProjectPaletteFilters(alloc, settings_value, work, scope, rows);
            try t.expectEqual(@as(usize, 1), palettes.rows.len);
            try t.expectEqualStrings(expected, palettes.rows[0].path);
            try t.expectEqualStrings("palettes/pick.json", palettes.forPath(expected).?[0]);
        }

        fn assertPlain(alloc: Allocator, settings_value: std.json.Value, work: []const u8, scope: []const u8, rows: []const packages.Package) !void {
            const policy = try compileProjectPackagePolicyProjection(alloc, settings_value, work, rows, null, true, scope);
            try t.expectEqual(@as(usize, 0), policy.installed.len);
            try t.expectEqual(@as(usize, 0), policy.personal.len);
            const palettes = try compileProjectPaletteFilters(alloc, settings_value, work, scope, rows);
            try t.expectEqual(@as(usize, 0), palettes.rows.len);
            for (rows) |row| try t.expect(!policy.hasPaletteMembers(row.path));
        }

        fn refuse(alloc: Allocator, settings_value: std.json.Value, work: []const u8, scope: []const u8, rows: []const packages.Package, failure: anyerror) !void {
            try t.expectError(failure, compileProjectPackagePolicyProjection(alloc, settings_value, work, rows, null, true, scope));
            try t.expectError(failure, compileProjectPaletteFilters(alloc, settings_value, work, scope, rows));
        }
    };

    const raw_typed = try Fixture.typed(a, source);
    const raw_plain = try Fixture.plain(a, source);
    const typed = try Fixture.settings(a, &.{raw_typed});
    const plain = try Fixture.settings(a, &.{raw_plain});
    try Fixture.check(a, typed, cwd, base, &.{held}, held.path);
    try Fixture.assertPlain(a, plain, cwd, base, &.{held});
    var disabled = held;
    disabled.skills_enabled = false;
    disabled.prompts_enabled = false;
    try Fixture.assertPlain(a, plain, cwd, base, &.{disabled});

    for ([_][]const packages.Package{ &.{legacy}, &.{same_name}, &.{ legacy, same_name } }) |rows| {
        try Fixture.refuse(a, typed, cwd, base, rows, error.UnregisteredProjectPackageMemberSource);
        try Fixture.refuse(a, plain, cwd, base, rows, error.UnregisteredProjectPackageMemberSource);
    }
    try Fixture.refuse(a, plain, cwd, base, &.{}, error.UnregisteredProjectPackageMemberSource);
    for ([_][]const packages.Package{ &.{ legacy, held, same_name }, &.{ held, same_name, legacy } }) |rows| {
        // The bare source is exact to .pi; the incumbent marked relative
        // source alone still refuses two distinct eligible registry keys.
        try Fixture.check(a, typed, cwd, base, rows, held.path);
        try Fixture.assertPlain(a, plain, cwd, base, rows);
        const marked = try Fixture.settings(a, &.{try Fixture.typed(a, "./" ++ source)});
        try Fixture.refuse(a, marked, cwd, base, rows, error.AmbiguousProjectPackageMemberSource);
    }
    for ([_][]const u8{ cwd, cwd ++ std.fs.path.sep_str ++ ".pI", cwd ++ std.fs.path.sep_str ++ "other" ++ std.fs.path.sep_str ++ ".pi", base ++ std.fs.path.sep_str }) |invalid_base| {
        try Fixture.refuse(a, typed, cwd, invalid_base, &.{held}, error.UnsupportedProjectPackageMemberSource);
        try Fixture.refuse(a, plain, cwd, invalid_base, &.{held}, error.UnsupportedProjectPackageMemberSource);
    }
    const native_unknown = try Fixture.settings(a, &.{try Fixture.typed(a, "name\\other")});
    try Fixture.refuse(a, native_unknown, cwd, base, &.{held}, if (comptime builtin.os.tag == .windows) error.UnregisteredProjectPackageMemberSource else error.UnsupportedProjectPackageMemberSource);
    for ([_][]const u8{ ".", "..", ".hidden", "NUL.md", "name.", "name:", "npm:other", "~", "*" }) |invalid| {
        try Fixture.refuse(a, try Fixture.settings(a, &.{try Fixture.typed(a, invalid)}), cwd, base, &.{held}, error.UnsupportedProjectPackageMemberSource);
    }
    const exact = try std.fmt.allocPrint(a, "path:{s}", .{held.path});
    for ([_][2][]const u8{
        .{ raw_typed, try Fixture.typed(a, "./" ++ source) },
        .{ raw_typed, try Fixture.typed(a, held.path) },
        .{ try Fixture.typed(a, exact), raw_typed },
        .{ raw_plain, try Fixture.typed(a, exact) },
        .{ raw_typed, try Fixture.plain(a, held.path) },
        .{ try Fixture.plain(a, "./" ++ source), raw_plain },
    }) |pair| {
        try Fixture.refuse(a, try Fixture.settings(a, &pair), cwd, base, &.{held}, error.DuplicateProjectPackageMemberSource);
    }
    const different_case = try Fixture.settings(a, &.{try Fixture.typed(a, "One-bundle")});
    try Fixture.refuse(a, different_case, cwd, base, &.{held}, error.UnregisteredProjectPackageMemberSource);
    try t.expectError(error.UnsupportedProjectPackageMemberSource, compileProjectPackagePolicyProjection(a, typed, cwd, &.{held}, null, true, null));
    try t.expectError(error.UnsupportedProjectPackageMemberSource, compileProjectPaletteFilters(a, typed, cwd, null, &.{held}));
    try t.expectError(error.UnsupportedPackageSelectionSource, parse(a, "{\"packages\":[\"one-bundle\"]}", base));
    const delta = try std.json.Stringify.valueAlloc(a, .{ .source = source, .autoload = false, .prompts = [_][]const u8{"-prompts/pick.md"} }, .{});
    try t.expectError(error.UnsupportedProjectPackageMemberSource, compileProjectPackagePolicyProjection(a, try Fixture.settings(a, &.{delta}), cwd, &.{}, &.{held}, true, base));
}
test "held native Windows parent migration admits only a single exact registered CWD component" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = fixture_base;
    const base = cwd ++ std.fs.path.sep_str ++ ".pi";
    const name = "project-local-pkg";
    const native = "..\\" ++ name;
    const portable = "../" ++ name;
    const cwd_row: packages.Package = .{ .name = "cwd fixture", .path = cwd ++ std.fs.path.sep_str ++ name };
    const held_row: packages.Package = .{ .name = "held fixture", .path = base ++ std.fs.path.sep_str ++ name };
    const Fixture = struct {
        fn typed(alloc: Allocator, source: []const u8) ![]const u8 {
            return std.json.Stringify.valueAlloc(alloc, .{
                .source = source,
                .prompts = [_][]const u8{"prompts/pick.md"},
                .themes = [_][]const u8{"palettes/pick.json"},
            }, .{});
        }

        fn plain(alloc: Allocator, source: []const u8) ![]const u8 {
            return std.json.Stringify.valueAlloc(alloc, source, .{});
        }

        fn settings(alloc: Allocator, entries: []const []const u8) !std.json.Value {
            const joined = try std.mem.join(alloc, ",", entries);
            const raw = try std.fmt.allocPrint(alloc, "{{\"packages\":[{s}]}}", .{joined});
            return std.json.parseFromSliceLeaky(std.json.Value, alloc, raw, .{});
        }

        fn check(alloc: Allocator, value: std.json.Value, work: []const u8, scope: []const u8, rows: []const packages.Package, expected: []const u8) !void {
            const policy = try compileProjectPackagePolicyProjection(alloc, value, work, rows, null, true, scope);
            try t.expectEqual(@as(usize, 1), policy.installed.len);
            try t.expectEqualStrings(expected, policy.installed[0].path);
            try t.expectEqualStrings("prompts/pick.md", policy.installed[0].filters.prompts.?[0]);
            try t.expect(policy.hasPaletteMembers(expected));
            const palettes = try compileProjectPaletteFilters(alloc, value, work, scope, rows);
            try t.expectEqual(@as(usize, 1), palettes.rows.len);
            try t.expectEqualStrings(expected, palettes.rows[0].path);
            try t.expectEqualStrings("palettes/pick.json", palettes.forPath(expected).?[0]);
        }

        fn assertPlain(alloc: Allocator, value: std.json.Value, work: []const u8, scope: []const u8, rows: []const packages.Package) !void {
            const policy = try compileProjectPackagePolicyProjection(alloc, value, work, rows, null, true, scope);
            try t.expectEqual(@as(usize, 0), policy.installed.len);
            try t.expectEqual(@as(usize, 0), policy.personal.len);
            const palettes = try compileProjectPaletteFilters(alloc, value, work, scope, rows);
            try t.expectEqual(@as(usize, 0), palettes.rows.len);
            for (rows) |row| try t.expect(!policy.hasPaletteMembers(row.path));
        }

        fn refuse(alloc: Allocator, value: std.json.Value, work: []const u8, scope: []const u8, rows: []const packages.Package, failure: anyerror) !void {
            try t.expectError(failure, compileProjectPackagePolicyProjection(alloc, value, work, rows, null, true, scope));
            try t.expectError(failure, compileProjectPaletteFilters(alloc, value, work, scope, rows));
        }
    };

    const native_typed = try Fixture.typed(a, native);
    const native_plain = try Fixture.plain(a, native);
    const typed = try Fixture.settings(a, &.{native_typed});
    const plain = try Fixture.settings(a, &.{native_plain});
    try Fixture.check(a, try Fixture.settings(a, &.{try Fixture.typed(a, portable)}), cwd, base, &.{cwd_row}, cwd_row.path);
    if (comptime builtin.os.tag == .windows) {
        try Fixture.check(a, typed, cwd, base, &.{cwd_row}, cwd_row.path);
        try Fixture.assertPlain(a, plain, cwd, base, &.{cwd_row});
        var disabled = cwd_row;
        disabled.skills_enabled = false;
        disabled.prompts_enabled = false;
        try Fixture.assertPlain(a, plain, cwd, base, &.{disabled});
        // No fallback to the settings-base registration, and the native
        // parent key remains unambiguous with an independently held row.
        try Fixture.refuse(a, typed, cwd, base, &.{held_row}, error.UnregisteredProjectPackageMemberSource);
        try Fixture.refuse(a, plain, cwd, base, &.{held_row}, error.UnregisteredProjectPackageMemberSource);
        try Fixture.refuse(a, plain, cwd, base, &.{}, error.UnregisteredProjectPackageMemberSource);
        for ([_][]const packages.Package{ &.{ held_row, cwd_row }, &.{ cwd_row, held_row } }) |rows| {
            try Fixture.check(a, typed, cwd, base, rows, cwd_row.path);
            try Fixture.assertPlain(a, plain, cwd, base, rows);
            const marked = try Fixture.settings(a, &.{try Fixture.typed(a, "./" ++ name)});
            try Fixture.refuse(a, marked, cwd, base, rows, error.AmbiguousProjectPackageMemberSource);
        }
        for ([_][]const u8{ cwd, cwd ++ std.fs.path.sep_str ++ ".pI", cwd ++ std.fs.path.sep_str ++ "other" ++ std.fs.path.sep_str ++ ".pi" }) |invalid_base| {
            try Fixture.refuse(a, typed, cwd, invalid_base, &.{cwd_row}, error.UnsupportedProjectPackageMemberSource);
            try Fixture.refuse(a, plain, cwd, invalid_base, &.{cwd_row}, error.UnsupportedProjectPackageMemberSource);
        }
        const exact = try std.fmt.allocPrint(a, "path:{s}", .{cwd_row.path});
        for ([_][2][]const u8{
            .{ native_typed, try Fixture.typed(a, portable) },
            .{ try Fixture.typed(a, exact), native_typed },
            .{ native_typed, try Fixture.plain(a, cwd_row.path) },
            .{ native_plain, try Fixture.typed(a, portable) },
            .{ try Fixture.plain(a, portable), native_plain },
        }) |pair| {
            try Fixture.refuse(a, try Fixture.settings(a, &pair), cwd, base, &.{cwd_row}, error.DuplicateProjectPackageMemberSource);
        }
        try Fixture.refuse(a, try Fixture.settings(a, &.{try Fixture.typed(a, "..\\unregistered")}), cwd, base, &.{cwd_row}, error.UnregisteredProjectPackageMemberSource);
        try Fixture.refuse(a, try Fixture.settings(a, &.{try Fixture.plain(a, "..\\unregistered")}), cwd, base, &.{cwd_row}, error.UnregisteredProjectPackageMemberSource);
        // The newly approved nested spelling is syntactically valid, but
        // still cannot select an unregistered CWD path in this single-row fixture.
        try Fixture.refuse(a, try Fixture.settings(a, &.{try Fixture.typed(a, "..\\vendor\\pkg")}), cwd, base, &.{cwd_row}, error.UnregisteredProjectPackageMemberSource);
        try Fixture.refuse(a, try Fixture.settings(a, &.{try Fixture.plain(a, "..\\vendor\\pkg")}), cwd, base, &.{cwd_row}, error.UnregisteredProjectPackageMemberSource);
        for ([_][]const u8{ "..\\", "..\\..\\pkg", "..\\.\\pkg", "..\\vendor/pkg", "..\\pkg\\", "..\\NUL.md", "..\\.hidden", "..\\*" }) |invalid| {
            try Fixture.refuse(a, try Fixture.settings(a, &.{try Fixture.typed(a, invalid)}), cwd, base, &.{cwd_row}, error.UnsupportedProjectPackageMemberSource);
            try Fixture.refuse(a, try Fixture.settings(a, &.{try Fixture.plain(a, invalid)}), cwd, base, &.{cwd_row}, error.UnsupportedProjectPackageMemberSource);
        }
    } else {
        // An actual non-Windows run continues to reject the native syntax.
        try Fixture.refuse(a, typed, cwd, base, &.{cwd_row}, error.UnsupportedProjectPackageMemberSource);
        try t.expectError(error.UnsupportedProjectPackageMemberSource, compileProjectPackagePolicyProjection(a, plain, cwd, &.{cwd_row}, null, true, base));
        try t.expectEqual(@as(usize, 0), (try compileProjectPaletteFilters(a, plain, cwd, base, &.{cwd_row})).rows.len);
    }
    try Fixture.refuse(a, try Fixture.settings(a, &.{try Fixture.typed(a, "../vendor\\pkg")}), cwd, base, &.{cwd_row}, error.UnsupportedProjectPackageMemberSource);
    try t.expectError(error.UnsupportedProjectPackageMemberSource, compileProjectPackagePolicyProjection(a, typed, cwd, &.{cwd_row}, null, true, null));
    try t.expectError(error.UnsupportedProjectPackageMemberSource, compileProjectPaletteFilters(a, typed, cwd, null, &.{cwd_row}));
    try t.expectError(error.UnsupportedPackageSelectionSource, parse(a, "{\"packages\":[\"..\\\\project-local-pkg\"]}", base));
    const delta = try std.json.Stringify.valueAlloc(a, .{ .source = native, .autoload = false, .prompts = [_][]const u8{"-prompts/pick.md"} }, .{});
    const delta_value = try Fixture.settings(a, &.{delta});
    if (builtin.os.tag == .windows) {
        const personal_delta = try compileProjectPackagePolicyProjection(a, delta_value, cwd, &.{}, &.{cwd_row}, true, base);
        try t.expectEqual(@as(usize, 0), personal_delta.installed.len);
        try t.expectEqual(@as(usize, 1), personal_delta.personal.len);
        try t.expectEqualStrings(cwd_row.path, personal_delta.personal[0].path);
        try t.expectEqual(@as(usize, 1), personal_delta.personalDenials(cwd_row.path).prompts.len);
        try t.expectEqualStrings("prompts/pick.md", personal_delta.personalDenials(cwd_row.path).prompts[0]);
    } else {
        try t.expectError(error.UnsupportedProjectPackageMemberSource, compileProjectPackagePolicyProjection(a, delta_value, cwd, &.{}, &.{cwd_row}, true, base));
    }
    try t.expectError(error.UnsupportedProjectPackageMemberSource, compileProjectPackagePolicyProjection(a, delta_value, cwd, &.{}, &.{cwd_row}, true, null));
    try t.expectError(error.UnsupportedProjectPackageMemberSource, compileProjectPackagePolicyProjection(a, delta_value, cwd, &.{}, &.{cwd_row}, true, cwd));
}
test "held native Windows nested parent keys use only portable CWD registration identities" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = fixture_base;
    const base = cwd ++ std.fs.path.sep_str ++ ".pi";
    const suffix = std.fs.path.sep_str ++ "vendor" ++ std.fs.path.sep_str ++ "pkg";
    const cwd_row: packages.Package = .{ .name = "cwd fixture", .path = cwd ++ suffix };
    const held_row: packages.Package = .{ .name = "held fixture", .path = base ++ suffix };
    const native = "..\\vendor\\pkg";
    const portable = "../vendor/pkg";
    const Fixture = struct {
        fn typed(alloc: Allocator, source: []const u8) ![]const u8 {
            return std.json.Stringify.valueAlloc(alloc, .{
                .source = source,
                .prompts = [_][]const u8{"prompts/keep.md"},
                .themes = [_][]const u8{"themes/keep.json"},
            }, .{});
        }

        fn plain(alloc: Allocator, source: []const u8) ![]const u8 {
            return std.json.Stringify.valueAlloc(alloc, source, .{});
        }

        fn settings(alloc: Allocator, entries: []const []const u8) !std.json.Value {
            const joined = try std.mem.join(alloc, ",", entries);
            const raw = try std.fmt.allocPrint(alloc, "{{\"packages\":[{s}]}}", .{joined});
            return std.json.parseFromSliceLeaky(std.json.Value, alloc, raw, .{});
        }

        fn check(alloc: Allocator, value: std.json.Value, work: []const u8, scope: []const u8, rows: []const packages.Package, expected: []const u8) !void {
            const policy = try compileProjectPackagePolicyProjection(alloc, value, work, rows, null, true, scope);
            try t.expectEqual(@as(usize, 1), policy.installed.len);
            try t.expectEqualStrings(expected, policy.installed[0].path);
            try t.expectEqualStrings("prompts/keep.md", policy.installed[0].filters.prompts.?[0]);
            const palettes = try compileProjectPaletteFilters(alloc, value, work, scope, rows);
            try t.expectEqual(@as(usize, 1), palettes.rows.len);
            try t.expectEqualStrings(expected, palettes.rows[0].path);
            try t.expectEqualStrings("themes/keep.json", palettes.forPath(expected).?[0]);
        }

        fn assertPlain(alloc: Allocator, value: std.json.Value, work: []const u8, scope: []const u8, rows: []const packages.Package) !void {
            const policy = try compileProjectPackagePolicyProjection(alloc, value, work, rows, null, true, scope);
            try t.expectEqual(@as(usize, 0), policy.installed.len);
            try t.expectEqual(@as(usize, 0), policy.personal.len);
            try t.expectEqual(@as(usize, 0), (try compileProjectPaletteFilters(alloc, value, work, scope, rows)).rows.len);
        }

        fn refuse(alloc: Allocator, value: std.json.Value, work: []const u8, scope: []const u8, rows: []const packages.Package, failure: anyerror) !void {
            try t.expectError(failure, compileProjectPackagePolicyProjection(alloc, value, work, rows, null, true, scope));
            try t.expectError(failure, compileProjectPaletteFilters(alloc, value, work, scope, rows));
        }
    };

    const native_typed = try Fixture.typed(a, native);
    const native_plain = try Fixture.plain(a, native);
    const typed = try Fixture.settings(a, &.{native_typed});
    const plain = try Fixture.settings(a, &.{native_plain});
    try Fixture.check(a, try Fixture.settings(a, &.{try Fixture.typed(a, portable)}), cwd, base, &.{cwd_row}, cwd_row.path);
    if (comptime builtin.os.tag == .windows) {
        try Fixture.check(a, typed, cwd, base, &.{cwd_row}, cwd_row.path);
        try Fixture.assertPlain(a, plain, cwd, base, &.{cwd_row});
        try Fixture.check(a, typed, cwd, base, &.{ held_row, cwd_row }, cwd_row.path);
        try Fixture.assertPlain(a, plain, cwd, base, &.{ cwd_row, held_row });
        try Fixture.refuse(a, typed, cwd, base, &.{held_row}, error.UnregisteredProjectPackageMemberSource);
        try Fixture.refuse(a, plain, cwd, base, &.{held_row}, error.UnregisteredProjectPackageMemberSource);
        try Fixture.refuse(a, plain, cwd, base, &.{}, error.UnregisteredProjectPackageMemberSource);
        const marked = try Fixture.settings(a, &.{try Fixture.typed(a, "./vendor/pkg")});
        try Fixture.refuse(a, marked, cwd, base, &.{ held_row, cwd_row }, error.AmbiguousProjectPackageMemberSource);
        for ([_][]const u8{ cwd, cwd ++ std.fs.path.sep_str ++ ".pI", base ++ std.fs.path.sep_str ++ "another" }) |wrong_base| {
            try Fixture.refuse(a, typed, cwd, wrong_base, &.{cwd_row}, error.UnsupportedProjectPackageMemberSource);
            try Fixture.refuse(a, plain, cwd, wrong_base, &.{cwd_row}, error.UnsupportedProjectPackageMemberSource);
        }
        const exact = try std.fmt.allocPrint(a, "path:{s}", .{cwd_row.path});
        for ([_][2][]const u8{
            .{ native_typed, try Fixture.typed(a, portable) },
            .{ try Fixture.typed(a, exact), native_typed },
            .{ native_typed, try Fixture.plain(a, cwd_row.path) },
            .{ native_plain, try Fixture.typed(a, portable) },
            .{ try Fixture.plain(a, "./vendor/pkg"), native_plain },
        }) |pair| {
            try Fixture.refuse(a, try Fixture.settings(a, &pair), cwd, base, &.{cwd_row}, error.DuplicateProjectPackageMemberSource);
        }
        for ([_][]const u8{ "..\\vendor\\unknown", "..\\Vendor\\pkg" }) |unknown| {
            try Fixture.refuse(a, try Fixture.settings(a, &.{try Fixture.typed(a, unknown)}), cwd, base, &.{cwd_row}, error.UnregisteredProjectPackageMemberSource);
            try Fixture.refuse(a, try Fixture.settings(a, &.{try Fixture.plain(a, unknown)}), cwd, base, &.{cwd_row}, error.UnregisteredProjectPackageMemberSource);
        }
        const too_long_component = "..\\vendor\\" ++ ("a" ** 97);
        const part = "b" ** 96;
        const too_long_path = "..\\" ++ part ++ "\\" ++ part ++ "\\" ++ part ++ "\\" ++ part;
        for ([_][]const u8{
            "..\\vendor/pkg",     "..\\vendor\\..\\pkg",           "..\\..\\vendor\\pkg", "..\\\\vendor\\pkg",
            "..\\vendor\\.\\pkg", "..\\vendor\\\\pkg",             "..\\vendor\\pkg\\",   "..\\vendor\\NUL.md",
            "..\\vendor\\*",      "..\\a\\b\\c\\d\\e\\f\\g\\h\\i", too_long_component,    too_long_path,
        }) |invalid| {
            try Fixture.refuse(a, try Fixture.settings(a, &.{try Fixture.typed(a, invalid)}), cwd, base, &.{cwd_row}, error.UnsupportedProjectPackageMemberSource);
            try Fixture.refuse(a, try Fixture.settings(a, &.{try Fixture.plain(a, invalid)}), cwd, base, &.{cwd_row}, error.UnsupportedProjectPackageMemberSource);
        }
    } else {
        try Fixture.refuse(a, typed, cwd, base, &.{cwd_row}, error.UnsupportedProjectPackageMemberSource);
        try t.expectError(error.UnsupportedProjectPackageMemberSource, compileProjectPackagePolicyProjection(a, plain, cwd, &.{cwd_row}, null, true, base));
        try t.expectEqual(@as(usize, 0), (try compileProjectPaletteFilters(a, plain, cwd, base, &.{cwd_row})).rows.len);
    }
    try Fixture.refuse(a, try Fixture.settings(a, &.{try Fixture.typed(a, "../vendor\\pkg")}), cwd, base, &.{cwd_row}, error.UnsupportedProjectPackageMemberSource);
    try t.expectError(error.UnsupportedProjectPackageMemberSource, compileProjectPackagePolicyProjection(a, typed, cwd, &.{cwd_row}, null, true, null));
    try t.expectError(error.UnsupportedProjectPackageMemberSource, compileProjectPaletteFilters(a, typed, cwd, null, &.{cwd_row}));
    try t.expectError(error.UnsupportedPackageSelectionSource, parse(a, "{\"packages\":[\"..\\\\vendor\\\\pkg\"]}", base));
    const delta = try std.json.Stringify.valueAlloc(a, .{ .source = native, .autoload = false, .prompts = [_][]const u8{"-prompts/keep.md"} }, .{});
    const delta_value = try Fixture.settings(a, &.{delta});
    if (builtin.os.tag == .windows) {
        const personal_delta = try compileProjectPackagePolicyProjection(a, delta_value, cwd, &.{}, &.{cwd_row}, true, base);
        try t.expectEqual(@as(usize, 0), personal_delta.installed.len);
        try t.expectEqual(@as(usize, 1), personal_delta.personal.len);
        try t.expectEqualStrings(cwd_row.path, personal_delta.personal[0].path);
        try t.expectEqual(@as(usize, 1), personal_delta.personalDenials(cwd_row.path).prompts.len);
        try t.expectEqualStrings("prompts/keep.md", personal_delta.personalDenials(cwd_row.path).prompts[0]);
    } else {
        try t.expectError(error.UnsupportedProjectPackageMemberSource, compileProjectPackagePolicyProjection(a, delta_value, cwd, &.{}, &.{cwd_row}, true, base));
    }
    try t.expectError(error.UnsupportedProjectPackageMemberSource, compileProjectPackagePolicyProjection(a, delta_value, cwd, &.{}, &.{cwd_row}, true, null));
    try t.expectError(error.UnsupportedProjectPackageMemberSource, compileProjectPackagePolicyProjection(a, delta_value, cwd, &.{}, &.{cwd_row}, true, cwd));
}
test "held native Windows unmarked nested child selects only the exact settings registry row" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = fixture_base;
    const base = cwd ++ std.fs.path.sep_str ++ ".pi";
    const suffix = std.fs.path.sep_str ++ "vendor" ++ std.fs.path.sep_str ++ "pkg";
    const held: packages.Package = .{ .name = "held fixture", .path = base ++ suffix };
    const legacy: packages.Package = .{ .name = "legacy fixture", .path = cwd ++ suffix };
    const native = "vendor\\pkg";
    const portable = "vendor/pkg";
    const Fixture = struct {
        fn typed(alloc: Allocator, source: []const u8) ![]const u8 {
            return std.json.Stringify.valueAlloc(alloc, .{
                .source = source,
                .prompts = [_][]const u8{"prompts/pick.md"},
                .themes = [_][]const u8{"palettes/pick.json"},
            }, .{});
        }

        fn plain(alloc: Allocator, source: []const u8) ![]const u8 {
            return std.json.Stringify.valueAlloc(alloc, source, .{});
        }

        fn settings(alloc: Allocator, entries: []const []const u8) !std.json.Value {
            const joined = try std.mem.join(alloc, ",", entries);
            const raw = try std.fmt.allocPrint(alloc, "{{\"packages\":[{s}]}}", .{joined});
            return std.json.parseFromSliceLeaky(std.json.Value, alloc, raw, .{});
        }

        fn check(alloc: Allocator, value: std.json.Value, work: []const u8, scope: []const u8, rows: []const packages.Package, expected: []const u8) !void {
            const policy = try compileProjectPackagePolicyProjection(alloc, value, work, rows, null, true, scope);
            try t.expectEqual(@as(usize, 1), policy.installed.len);
            try t.expectEqualStrings(expected, policy.installed[0].path);
            try t.expectEqualStrings("prompts/pick.md", policy.installed[0].filters.prompts.?[0]);
            const palettes = try compileProjectPaletteFilters(alloc, value, work, scope, rows);
            try t.expectEqual(@as(usize, 1), palettes.rows.len);
            try t.expectEqualStrings(expected, palettes.rows[0].path);
            try t.expectEqualStrings("palettes/pick.json", palettes.forPath(expected).?[0]);
        }

        fn assertPlain(alloc: Allocator, value: std.json.Value, work: []const u8, scope: []const u8, rows: []const packages.Package) !void {
            const policy = try compileProjectPackagePolicyProjection(alloc, value, work, rows, null, true, scope);
            try t.expectEqual(@as(usize, 0), policy.installed.len);
            try t.expectEqual(@as(usize, 0), policy.personal.len);
            try t.expectEqual(@as(usize, 0), (try compileProjectPaletteFilters(alloc, value, work, scope, rows)).rows.len);
        }

        fn refuse(alloc: Allocator, value: std.json.Value, work: []const u8, scope: []const u8, rows: []const packages.Package, failure: anyerror) !void {
            try t.expectError(failure, compileProjectPackagePolicyProjection(alloc, value, work, rows, null, true, scope));
            try t.expectError(failure, compileProjectPaletteFilters(alloc, value, work, scope, rows));
        }
    };

    const raw_typed = try Fixture.typed(a, native);
    const raw_plain = try Fixture.plain(a, native);
    const typed = try Fixture.settings(a, &.{raw_typed});
    const plain = try Fixture.settings(a, &.{raw_plain});
    try Fixture.check(a, try Fixture.settings(a, &.{try Fixture.typed(a, portable)}), cwd, base, &.{held}, held.path);
    if (comptime builtin.os.tag == .windows) {
        try Fixture.check(a, typed, cwd, base, &.{held}, held.path);
        try Fixture.assertPlain(a, plain, cwd, base, &.{held});
        try Fixture.refuse(a, typed, cwd, base, &.{legacy}, error.UnregisteredProjectPackageMemberSource);
        try Fixture.refuse(a, plain, cwd, base, &.{legacy}, error.UnregisteredProjectPackageMemberSource);
        try Fixture.refuse(a, plain, cwd, base, &.{}, error.UnregisteredProjectPackageMemberSource);
        for ([_][]const packages.Package{ &.{ legacy, held }, &.{ held, legacy } }) |rows| {
            try Fixture.check(a, typed, cwd, base, rows, held.path);
            try Fixture.assertPlain(a, plain, cwd, base, rows);
            const marked = try Fixture.settings(a, &.{try Fixture.typed(a, "./vendor/pkg")});
            try Fixture.refuse(a, marked, cwd, base, rows, error.AmbiguousProjectPackageMemberSource);
            const old_portable = try Fixture.settings(a, &.{try Fixture.typed(a, portable)});
            try Fixture.refuse(a, old_portable, cwd, base, rows, error.AmbiguousProjectPackageMemberSource);
        }
        for ([_][]const u8{ cwd, cwd ++ std.fs.path.sep_str ++ ".pI", base ++ std.fs.path.sep_str ++ "other" }) |wrong_base| {
            try Fixture.refuse(a, typed, cwd, wrong_base, &.{held}, error.UnsupportedProjectPackageMemberSource);
            try Fixture.refuse(a, plain, cwd, wrong_base, &.{held}, error.UnsupportedProjectPackageMemberSource);
        }

        // Existing native absolute and path: keys remain unchanged.
        const exact = try std.fmt.allocPrint(a, "path:{s}", .{held.path});
        try Fixture.check(a, try Fixture.settings(a, &.{try Fixture.typed(a, held.path)}), cwd, base, &.{held}, held.path);
        try Fixture.check(a, try Fixture.settings(a, &.{try Fixture.typed(a, exact)}), cwd, base, &.{held}, held.path);
        for ([_][2][]const u8{
            .{ raw_typed, try Fixture.typed(a, portable) },
            .{ try Fixture.typed(a, "./vendor/pkg"), raw_typed },
            .{ try Fixture.typed(a, exact), raw_typed },
            .{ raw_typed, try Fixture.plain(a, held.path) },
            .{ raw_plain, try Fixture.typed(a, portable) },
            .{ try Fixture.plain(a, portable), raw_plain },
        }) |pair| {
            try Fixture.refuse(a, try Fixture.settings(a, &pair), cwd, base, &.{held}, error.DuplicateProjectPackageMemberSource);
        }
        for ([_][]const u8{ "vendor\\unknown", "Vendor\\pkg" }) |unknown| {
            try Fixture.refuse(a, try Fixture.settings(a, &.{try Fixture.typed(a, unknown)}), cwd, base, &.{held}, error.UnregisteredProjectPackageMemberSource);
            try Fixture.refuse(a, try Fixture.settings(a, &.{try Fixture.plain(a, unknown)}), cwd, base, &.{held}, error.UnregisteredProjectPackageMemberSource);
        }
        // The precise existing 384-byte, eight-component and 96-byte component
        // bounds remain the portable grammar's bounds after lexical conversion.
        const part = "a" ** 96;
        const max_path = part ++ "\\" ++ part ++ "\\" ++ part ++ "\\" ++ ("b" ** 93);
        const max_row: packages.Package = .{ .name = "max fixture", .path = base ++ "\\" ++ max_path };
        try t.expectEqual(@as(usize, 384), max_path.len);
        try Fixture.check(a, try Fixture.settings(a, &.{try Fixture.typed(a, max_path)}), cwd, base, &.{max_row}, max_row.path);
        const eight = "a\\b\\c\\d\\e\\f\\g\\h";
        const eight_row: packages.Package = .{ .name = "eight fixture", .path = base ++ "\\" ++ eight };
        try Fixture.check(a, try Fixture.settings(a, &.{try Fixture.typed(a, eight)}), cwd, base, &.{eight_row}, eight_row.path);
        const too_long = part ++ "\\" ++ part ++ "\\" ++ part ++ "\\" ++ ("b" ** 94);
        for ([_][]const u8{
            "vendor/pkg\\nested",      "vendor\\pkg/nested", "vendor\\..\\pkg", "vendor\\.\\pkg", ".\\vendor\\pkg",
            "vendor\\\\pkg",           "vendor\\pkg\\",      "vendor\\NUL.md",  "vendor\\*",      "a\\b\\c\\d\\e\\f\\g\\h\\i",
            "vendor\\" ++ ("a" ** 97), too_long,
        }) |invalid| {
            try Fixture.refuse(a, try Fixture.settings(a, &.{try Fixture.typed(a, invalid)}), cwd, base, &.{held}, error.UnsupportedProjectPackageMemberSource);
        }
    } else {
        try Fixture.refuse(a, typed, cwd, base, &.{held}, error.UnsupportedProjectPackageMemberSource);
        try t.expectError(error.UnsupportedProjectPackageMemberSource, compileProjectPackagePolicyProjection(a, plain, cwd, &.{held}, null, true, base));
        try t.expectEqual(@as(usize, 0), (try compileProjectPaletteFilters(a, plain, cwd, base, &.{held})).rows.len);
    }
    try t.expectError(error.UnsupportedProjectPackageMemberSource, compileProjectPackagePolicyProjection(a, typed, cwd, &.{held}, null, true, null));
    try t.expectError(error.UnsupportedProjectPackageMemberSource, compileProjectPaletteFilters(a, typed, cwd, null, &.{held}));
    try t.expectError(error.UnsupportedPackageSelectionSource, parse(a, "{\"packages\":[\"vendor\\\\pkg\"]}", base));
    const delta = try std.json.Stringify.valueAlloc(a, .{ .source = native, .autoload = false, .prompts = [_][]const u8{"-prompts/pick.md"} }, .{});
    try t.expectError(error.UnsupportedProjectPackageMemberSource, compileProjectPackagePolicyProjection(a, try Fixture.settings(a, &.{delta}), cwd, &.{}, &.{held}, true, base));
}
test "held registered project literal exclusions subtract only from positive members" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = fixture_base;
    const base = cwd ++ std.fs.path.sep_str ++ ".pi";
    const row: packages.Package = .{ .name = "installed-subtract", .path = base ++ std.fs.path.sep_str ++ "bundle" };
    const inputs = [_][]const u8{
        "{\"packages\":[{\"source\":\"./bundle\",\"skills\":[\"skills/first.md\",\"skills/drop.md\",\"-./skills/drop.md\",\"skills/last.md\"],\"prompts\":[\"./prompts/drop.md\",\"-prompts/drop.md\"],\"themes\":[\"palettes/first.json\",\"palettes/drop.json\",\"palettes/last.json\",\"-./palettes/drop.json\"]}]}",
        "{\"packages\":[{\"source\":\"./bundle\",\"skills\":[\"-./skills/drop.md\",\"skills/first.md\",\"skills/drop.md\",\"skills/last.md\"],\"prompts\":[\"-prompts/drop.md\",\"./prompts/drop.md\"],\"themes\":[\"-./palettes/drop.json\",\"palettes/first.json\",\"palettes/drop.json\",\"palettes/last.json\"]}]}",
    };
    for (inputs) |raw| {
        const settings = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
        const policy = try compileProjectPackagePolicyProjection(a, settings, cwd, &.{row}, null, true, base);
        const selected = projectMemberFilters(policy.installed, row.path) orelse return error.TestUnexpectedResult;
        try t.expectEqual(@as(usize, 2), selected.skills.?.len);
        try t.expectEqualStrings("skills/first.md", selected.skills.?[0]);
        try t.expectEqualStrings("skills/last.md", selected.skills.?[1]);
        try t.expectEqual(@as(usize, 0), selected.prompts.?.len);
        try t.expect(policy.hasPaletteMembers(row.path));
        try t.expectEqual(@as(usize, 0), policy.personal.len);
        const palettes = try compileProjectPaletteFilters(a, settings, cwd, base, &.{row});
        const retained = palettes.forPath(row.path) orelse return error.TestUnexpectedResult;
        try t.expectEqual(@as(usize, 2), retained.len);
        try t.expectEqualStrings("palettes/first.json", retained[0]);
        try t.expectEqualStrings("palettes/last.json", retained[1]);
        try t.expectEqual(@as(usize, 0), palettes.personal_rows.len);
    }
    const exhausted = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"packages\":[{\"source\":\"./bundle\",\"skills\":[\"skills/drop.md\",\"-skills/drop.md\"],\"prompts\":[\"-prompts/drop.md\",\"prompts/drop.md\"],\"themes\":[\"palettes/drop.json\",\"-palettes/drop.json\"]}]}", .{});
    const empty = try compileProjectPackagePolicyProjection(a, exhausted, cwd, &.{row}, null, true, base);
    const members = projectMemberFilters(empty.installed, row.path).?;
    try t.expectEqual(@as(usize, 0), members.skills.?.len);
    try t.expectEqual(@as(usize, 0), members.prompts.?.len);
    try t.expect(empty.hasPaletteMembers(row.path));
    try t.expectEqual(@as(usize, 0), (try compileProjectPaletteFilters(a, exhausted, cwd, base, &.{row})).forPath(row.path).?.len);

    const refusals = [_]struct { field: []const u8, list: []const u8, failure: anyerror }{
        .{ .field = "skills", .list = "[\"-skills/drop.md\"]", .failure = error.InvalidPackageSkillFilter },
        .{ .field = "skills", .list = "[\"skills/keep.md\",\"-skills/other.md\"]", .failure = error.InvalidPackageSkillFilter },
        .{ .field = "skills", .list = "[\"skills/keep.md\",\"-../skills/keep.md\"]", .failure = error.InvalidPackageSkillPath },
        .{ .field = "skills", .list = "[\"skills/keep.md\",\"./skills/keep.md\",\"-skills/keep.md\"]", .failure = error.DuplicatePackageSkillPath },
        .{ .field = "prompts", .list = "[\"-prompts/drop.md\"]", .failure = error.InvalidPackagePromptFilter },
        .{ .field = "prompts", .list = "[\"prompts/keep.md\",\"-prompts/other.md\"]", .failure = error.InvalidPackagePromptFilter },
        .{ .field = "prompts", .list = "[\"prompts/keep.md\",\"-prompts/*.md\"]", .failure = error.InvalidPackagePromptPath },
        .{ .field = "prompts", .list = "[\"prompts/keep.md\",\"-./prompts/keep.md\",\"-prompts/keep.md\"]", .failure = error.DuplicatePackagePromptPath },
        .{ .field = "themes", .list = "[\"-palettes/drop.json\"]", .failure = error.InvalidPackagePaletteFilter },
        .{ .field = "themes", .list = "[\"palettes/keep.json\",\"-palettes/other.json\"]", .failure = error.InvalidPackagePaletteFilter },
        .{ .field = "themes", .list = "[\"palettes/keep.json\",\"-../palettes/keep.json\"]", .failure = error.InvalidPackagePalettePath },
        .{ .field = "themes", .list = "[\"palettes/keep.json\",\"-./palettes/keep.json\",\"-palettes/keep.json\"]", .failure = error.DuplicatePackagePalettePath },
        .{ .field = "themes", .list = "[\"palettes/keep.json\",\"-palettes/keep.json\",\"+palettes/other.json\"]", .failure = error.InvalidPackagePalettePath },
        .{ .field = "themes", .list = "[\"palettes/keep.json\",\"-palettes/KEEP.json\"]", .failure = error.InvalidPackagePaletteFilter },
    };
    for (refusals) |example| {
        const raw = try std.fmt.allocPrint(a, "{{\"packages\":[{{\"source\":\"./bundle\",\"{s}\":{s}}}]}}", .{ example.field, example.list });
        const settings = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
        try t.expectError(example.failure, compileProjectPackagePolicyProjection(a, settings, cwd, &.{row}, null, true, base));
        if (std.mem.eql(u8, example.field, "themes")) try t.expectError(example.failure, compileProjectPaletteFilters(a, settings, cwd, base, &.{row}));
    }
    var too_many = [_][]const u8{"prompts/keep.md"} ** (packages.max_prompt_members + 1);
    too_many[too_many.len - 1] = "-prompts/keep.md";
    const over_limit = try std.json.parseFromSliceLeaky(std.json.Value, a, try std.json.Stringify.valueAlloc(a, too_many, .{}), .{});
    try t.expectError(error.InvalidPackagePromptFilter, parseInstalledProjectMembers(a, over_limit, .prompt, true));
    const non_string = try std.json.parseFromSliceLeaky(std.json.Value, a, "[\"prompts/keep.md\",false,\"-prompts/keep.md\"]", .{});
    try t.expectError(error.InvalidPackagePromptFilter, parseInstalledProjectMembers(a, non_string, .prompt, true));
    // Non-held compatibility and personal typed policies remain literal-only.
    const signed = try std.json.parseFromSliceLeaky(std.json.Value, a, "[\"prompts/keep.md\",\"-prompts/keep.md\"]", .{});
    try t.expectError(error.InvalidPackagePromptPath, parseInstalledProjectMembers(a, signed, .prompt, false));
    try t.expectError(error.InvalidPackagePromptPath, parseMarkdownMembers(a, signed, false));
    const signed_palette = try std.json.parseFromSliceLeaky(std.json.Value, a, "[\"palettes/keep.json\",\"-palettes/keep.json\"]", .{});
    try t.expectError(error.InvalidPackagePalettePath, parsePaletteMembers(a, signed_palette));
}

test "held registered project literal bang file exclusions only subtract exact positive members" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    inline for ([_]InstalledProjectMemberKind{ .skill, .prompt, .palette }) |kind| {
        const first = switch (kind) {
            .skill => "skills/first.md",
            .prompt => "prompts/first.md",
            .palette => "palettes/first.json",
        };
        const drop = switch (kind) {
            .skill => "skills/drop.md",
            .prompt => "prompts/drop.md",
            .palette => "palettes/drop.json",
        };
        const last = switch (kind) {
            .skill => "skills/last.md",
            .prompt => "prompts/last.md",
            .palette => "palettes/last.json",
        };
        const invalid = switch (kind) {
            .skill => error.InvalidPackageSkillFilter,
            .prompt => error.InvalidPackagePromptFilter,
            .palette => error.InvalidPackagePaletteFilter,
        };
        const invalid_path = switch (kind) {
            .skill => error.InvalidPackageSkillPath,
            .prompt => error.InvalidPackagePromptPath,
            .palette => error.InvalidPackagePalettePath,
        };
        const duplicate = switch (kind) {
            .skill => error.DuplicatePackageSkillPath,
            .prompt => error.DuplicatePackagePromptPath,
            .palette => error.DuplicatePackagePalettePath,
        };
        const bang = try std.fmt.allocPrint(a, "!{s}", .{drop});
        const minus = try std.fmt.allocPrint(a, "-{s}", .{drop});
        const minus_last = try std.fmt.allocPrint(a, "-{s}", .{last});
        const unmatched = try std.fmt.allocPrint(a, "!{s}", .{last});
        const basename = try std.fmt.allocPrint(a, "!{s}", .{std.fs.path.basename(drop)});
        const alias = try std.fmt.allocPrint(a, "!./{s}", .{drop});
        const unsafe = try std.fmt.allocPrint(a, "!../{s}", .{drop});
        const wildcard = try std.fmt.allocPrint(a, "!{s}/**/*{s}", .{ std.fs.path.dirname(drop).?, std.fs.path.extension(drop) });
        const parent = try std.fmt.allocPrint(a, "!{s}", .{std.fs.path.dirname(drop).?});
        const plus = try std.fmt.allocPrint(a, "+{s}", .{last});

        for ([_][4][]const u8{
            .{ first, drop, bang, last },
            .{ bang, first, drop, last },
        }) |items| {
            const val = try std.json.parseFromSliceLeaky(std.json.Value, a, try std.json.Stringify.valueAlloc(a, items, .{}), .{});
            const kept = try parseInstalledProjectMembers(a, val, kind, true);
            try t.expectEqual(@as(usize, 2), kept.len);
            try t.expectEqualStrings(first, kept[0]);
            try t.expectEqualStrings(last, kept[1]);
            try t.expectError(invalid_path, parseInstalledProjectMembers(a, val, kind, false));
        }
        const exhausted = try std.json.parseFromSliceLeaky(std.json.Value, a, try std.json.Stringify.valueAlloc(a, [_][]const u8{ drop, bang }, .{}), .{});
        try t.expectEqual(@as(usize, 0), (try parseInstalledProjectMembers(a, exhausted, kind, true)).len);
        const mixed = try std.json.parseFromSliceLeaky(std.json.Value, a, try std.json.Stringify.valueAlloc(a, [_][]const u8{ first, drop, minus_last, bang, last }, .{}), .{});
        const survivor = try parseInstalledProjectMembers(a, mixed, kind, true);
        try t.expectEqual(@as(usize, 1), survivor.len);
        try t.expectEqualStrings(first, survivor[0]);

        const refusals = [_]struct { items: []const []const u8, failure: anyerror }{
            .{ .items = &.{bang}, .failure = invalid },
            .{ .items = &.{ drop, unmatched }, .failure = invalid },
            .{ .items = &.{ drop, basename }, .failure = invalid_path },
            .{ .items = &.{ drop, alias }, .failure = invalid_path },
            .{ .items = &.{ drop, unsafe }, .failure = invalid_path },
            .{ .items = &.{ drop, wildcard }, .failure = invalid_path },
            .{ .items = &.{ drop, parent }, .failure = invalid_path },
            .{ .items = &.{ drop, bang, plus }, .failure = invalid_path },
            .{ .items = &.{ drop, bang, bang }, .failure = duplicate },
            .{ .items = &.{ drop, bang, minus }, .failure = duplicate },
            .{ .items = &.{ drop, minus, bang }, .failure = duplicate },
        };
        for (refusals) |example| {
            const val = try std.json.parseFromSliceLeaky(std.json.Value, a, try std.json.Stringify.valueAlloc(a, example.items, .{}), .{});
            try t.expectError(example.failure, parseInstalledProjectMembers(a, val, kind, true));
        }
    }
    const mapped = try std.json.parseFromSliceLeaky(std.json.Value, a, "[\"skills/review/SKILL.md\",\"!skills/review/SKILL.md\",\"-skills/review\"]", .{});
    try t.expectError(error.DuplicatePackageSkillPath, parseInstalledProjectMembers(a, mapped, .skill, true));
    const no_parent = try std.json.parseFromSliceLeaky(std.json.Value, a, "[\"skills/review/SKILL.md\",\"!skills/review\"]", .{});
    try t.expectError(error.InvalidPackageSkillPath, parseInstalledProjectMembers(a, no_parent, .skill, true));
}

test "held project exact force restores only listed positives with stable exclusion precedence" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Fixture = struct {
        fn parseList(alloc: Allocator, items: []const []const u8) !std.json.Value {
            return std.json.parseFromSliceLeaky(std.json.Value, alloc, try std.json.Stringify.valueAlloc(alloc, items, .{}), .{});
        }
    };
    inline for ([_]InstalledProjectMemberKind{ .skill, .prompt, .palette }) |kind| {
        const directory = switch (kind) {
            .skill => "skills/",
            .prompt => "prompts/",
            .palette => "palettes/",
        };
        const extension = if (kind == .palette) ".json" else ".md";
        const first = directory ++ "restore-first" ++ extension;
        const keep_first = directory ++ "keep-first" ++ extension;
        const forced = directory ++ "force-drop" ++ extension;
        const second = directory ++ "restore-second" ++ extension;
        const keep_second = directory ++ "keep-second" ++ extension;
        const soft_drop = directory ++ "soft-drop" ++ extension;
        const bang_first = "!" ++ first;
        const bang_second = "!" ++ second;
        const bang_drop = "!" ++ soft_drop;
        const plus_first = "+" ++ first;
        const plus_second = "+" ++ second;
        const plus_forced = "+" ++ forced;
        const minus_forced = "-" ++ forced;
        const invalid_path = switch (kind) {
            .skill => error.InvalidPackageSkillPath,
            .prompt => error.InvalidPackagePromptPath,
            .palette => error.InvalidPackagePalettePath,
        };
        const invalid = switch (kind) {
            .skill => error.InvalidPackageSkillFilter,
            .prompt => error.InvalidPackagePromptFilter,
            .palette => error.InvalidPackagePaletteFilter,
        };
        const duplicate = switch (kind) {
            .skill => error.DuplicatePackageSkillPath,
            .prompt => error.DuplicatePackagePromptPath,
            .palette => error.DuplicatePackagePalettePath,
        };
        for ([_][]const []const u8{
            &.{ first, keep_first, forced, second, keep_second, soft_drop, bang_first, bang_second, bang_drop, plus_second, plus_first, plus_forced, minus_forced },
            &.{ minus_forced, plus_first, bang_drop, plus_forced, first, bang_second, keep_first, forced, plus_second, second, bang_first, keep_second, soft_drop },
        }) |items| {
            const value = try Fixture.parseList(a, items);
            const selected = try parseInstalledProjectMembers(a, value, kind, true);
            try t.expectEqual(@as(usize, 4), selected.len);
            try t.expectEqualStrings(keep_first, selected[0]);
            try t.expectEqualStrings(keep_second, selected[1]);
            try t.expectEqualStrings(first, selected[2]);
            try t.expectEqualStrings(second, selected[3]);
            try t.expectError(invalid_path, parseInstalledProjectMembers(a, value, kind, false));
        }
        const retained = try parseInstalledProjectMembers(a, try Fixture.parseList(a, &.{ first, plus_first, keep_first }), kind, true);
        try t.expectEqual(@as(usize, 2), retained.len);
        try t.expectEqualStrings(first, retained[0]);
        try t.expectEqualStrings(keep_first, retained[1]);
        const exhausted = try parseInstalledProjectMembers(a, try Fixture.parseList(a, &.{ plus_forced, minus_forced, forced }), kind, true);
        try t.expectEqual(@as(usize, 0), exhausted.len);

        const refuses = [_]struct { list: []const []const u8, failure: anyerror }{
            .{ .list = &.{plus_first}, .failure = invalid_path },
            .{ .list = &.{ first, plus_second }, .failure = invalid_path },
            .{ .list = &.{ first, "+" ++ directory ++ "*" ++ extension }, .failure = invalid_path },
            .{ .list = &.{ first, "+../" ++ first }, .failure = invalid_path },
            .{ .list = &.{ first, "+" ++ directory ++ "RESTORE-first" ++ extension }, .failure = invalid_path },
            .{ .list = &.{ first, plus_first, plus_first }, .failure = duplicate },
            .{ .list = &.{ first, plus_first, "+./" ++ first }, .failure = duplicate },
            .{ .list = &.{ first, plus_first, bang_first, "-" ++ first }, .failure = duplicate },
            .{ .list = &.{ first, plus_first, bang_second }, .failure = invalid },
            .{ .list = &.{ first, plus_first, first }, .failure = duplicate },
        };
        for (refuses) |row| {
            try t.expectError(row.failure, parseInstalledProjectMembers(a, try Fixture.parseList(a, row.list), kind, true));
        }
        if (kind == .skill) {
            const marker = "skills/example/SKILL.md";
            const empty = try parseInstalledProjectMembers(a, try Fixture.parseList(a, &.{ marker, "+" ++ marker, "-skills/example" }), kind, true);
            try t.expectEqual(@as(usize, 0), empty.len);
            try t.expectError(duplicate, parseInstalledProjectMembers(a, try Fixture.parseList(a, &.{ marker, "+" ++ marker, "-" ++ "skills/example", "!" ++ marker }), kind, true));
            const still_listed = try parseInstalledProjectMembers(a, try Fixture.parseList(a, &.{ marker, "+skills/example" }), kind, true);
            try t.expectEqual(@as(usize, 1), still_listed.len);
            try t.expectEqualStrings(marker, still_listed[0]);
            try t.expectError(invalid_path, parseInstalledProjectMembers(a, try Fixture.parseList(a, &.{ marker, "+skills/other" }), kind, true));
        }
    }
}
test "held project skill force inclusion restores only its listed immediate marker" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Fixture = struct {
        fn list(alloc: Allocator, terms: []const []const u8) !std.json.Value {
            return std.json.parseFromSliceLeaky(std.json.Value, alloc, try std.json.Stringify.valueAlloc(alloc, terms, .{}), .{});
        }
        fn expectMembers(alloc: Allocator, terms: []const []const u8, expected: []const []const u8) !void {
            const members = try parseInstalledProjectMembers(alloc, try list(alloc, terms), .skill, true);
            try t.expectEqual(expected.len, members.len);
            for (expected, members) |want, got| try t.expectEqualStrings(want, got);
        }
    };
    const marker = "skills/review/SKILL.md";
    const sibling = "skills/reviewer/SKILL.md";
    const nested = "skills/review/child/SKILL.md";
    const ordinary = "skills/review/ordinary.md";
    for ([_][]const []const u8{
        &.{ marker, sibling, ordinary, nested, "!" ++ marker, "!" ++ sibling, "+./skills/reviewer", "+skills/review" },
        &.{ "+skills/reviewer", "!" ++ marker, marker, "+./skills/review", sibling, ordinary, nested, "!" ++ sibling },
    }) |terms| {
        try Fixture.expectMembers(a, terms, &.{ ordinary, nested, marker, sibling });
        try t.expectError(error.InvalidPackageSkillPath, parseInstalledProjectMembers(a, try Fixture.list(a, terms), .skill, false));
    }
    try Fixture.expectMembers(a, &.{ marker, sibling, ordinary, "!skills/review/SK*.md", "+skills/review", "-" ++ marker }, &.{ sibling, ordinary });
    try Fixture.expectMembers(a, &.{ "-" ++ marker, "+./skills/review", "!skills/review/SK*.md", marker }, &.{});
    // A .md spelling can denote a file or an immediate marker parent in a
    // synthetic list. The pre-existing exact-file rule always wins first.
    const file = "skills/review.md";
    const colliding = file ++ "/SKILL.md";
    try Fixture.expectMembers(a, &.{ colliding, file, "!" ++ file, "!" ++ colliding, "+" ++ file }, &.{file});
    try Fixture.expectMembers(a, &.{ colliding, "!" ++ colliding, "+" ++ file }, &.{colliding});

    const invalid = error.InvalidPackageSkillPath;
    const duplicate = error.DuplicatePackageSkillPath;
    const failures = [_]struct { terms: []const []const u8, err: anyerror }{
        .{ .terms = &.{"+skills/review"}, .err = invalid },
        .{ .terms = &.{ sibling, nested, ordinary, "+skills/review" }, .err = invalid },
        .{ .terms = &.{ "review/SKILL.md", "+review" }, .err = invalid },
        .{ .terms = &.{ marker, "+skills/Review" }, .err = invalid },
        .{ .terms = &.{ marker, "+././skills/review" }, .err = invalid },
        .{ .terms = &.{ marker, "+skills/review/" }, .err = invalid },
        .{ .terms = &.{ marker, "+skills/../review" }, .err = invalid },
        .{ .terms = &.{ marker, "+skills/rev*" }, .err = invalid },
        .{ .terms = &.{ marker, "+skills/review", "+./skills/review" }, .err = duplicate },
        .{ .terms = &.{ marker, "+skills/review", "+" ++ marker }, .err = duplicate },
        .{ .terms = &.{ "+" ++ marker, "+./skills/review", marker }, .err = duplicate },
    };
    for (failures) |case| try t.expectError(case.err, parseInstalledProjectMembers(a, try Fixture.list(a, case.terms), .skill, true));
    const other = try Fixture.list(a, &.{ "prompts/review/SKILL.md", "+prompts/review" });
    try t.expectError(error.InvalidPackagePromptPath, parseInstalledProjectMembers(a, other, .prompt, true));
    try t.expectError(error.InvalidPackagePalettePath, parseInstalledProjectMembers(a, try Fixture.list(a, &.{ "themes/review/style.json", "+themes/review" }), .palette, true));
}

test "held project leaf wildcard narrows only explicit positive members with exact final precedence" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Fixture = struct {
        fn list(alloc: Allocator, terms: []const []const u8) !std.json.Value {
            return std.json.parseFromSliceLeaky(std.json.Value, alloc, try std.json.Stringify.valueAlloc(alloc, terms, .{}), .{});
        }
    };
    inline for ([_]InstalledProjectMemberKind{ .skill, .prompt, .palette }) |kind| {
        const parent = switch (kind) {
            .skill => "skills/",
            .prompt => "prompts/",
            .palette => "palettes/",
        };
        const ext = if (kind == .palette) ".json" else ".md";
        const restore_first = parent ++ "wild-r1" ++ ext;
        const forced = parent ++ "wild-force" ++ ext;
        const restore_second = parent ++ "wild-r2" ++ ext;
        const dropped = parent ++ "wild-drop" ++ ext;
        const zero = parent ++ "wild-" ++ ext;
        const keep = parent ++ "keep" ++ ext;
        const nested = parent ++ "nested/wild-child" ++ ext;
        const sibling = "other/wild-child" ++ ext;
        const different_case = parent ++ "WILD-case" ++ ext;
        const wildcard = "!" ++ parent ++ "wild-*" ++ ext;
        const plus_first = "+" ++ restore_first;
        const plus_second = "+" ++ restore_second;
        const plus_forced = "+" ++ forced;
        const minus_forced = "-" ++ forced;
        const invalid = switch (kind) {
            .skill => error.InvalidPackageSkillFilter,
            .prompt => error.InvalidPackagePromptFilter,
            .palette => error.InvalidPackagePaletteFilter,
        };
        const invalid_path = switch (kind) {
            .skill => error.InvalidPackageSkillPath,
            .prompt => error.InvalidPackagePromptPath,
            .palette => error.InvalidPackagePalettePath,
        };
        const duplicate = switch (kind) {
            .skill => error.DuplicatePackageSkillPath,
            .prompt => error.DuplicatePackagePromptPath,
            .palette => error.DuplicatePackagePalettePath,
        };
        for ([_][]const []const u8{
            &.{ restore_first, keep, forced, restore_second, nested, sibling, different_case, dropped, zero, wildcard, plus_second, plus_first, plus_forced, minus_forced },
            &.{ minus_forced, plus_second, wildcard, restore_first, keep, plus_first, forced, restore_second, nested, plus_forced, sibling, different_case, dropped, zero },
        }) |terms| {
            const value = try Fixture.list(a, terms);
            const kept = try parseInstalledProjectMembers(a, value, kind, true);
            // Only one leaf under the byte-exact parent is matched. The
            // star may match zero bytes; nested, sibling and case variants
            // remain unaffected. Restorations append in positive order.
            const expected = [_][]const u8{ keep, nested, sibling, different_case, restore_first, restore_second };
            try t.expectEqual(expected.len, kept.len);
            for (expected, kept) |want, actual| try t.expectEqualStrings(want, actual);
            try t.expectError(invalid_path, parseInstalledProjectMembers(a, value, kind, false));
        }
        const disjoint = try parseInstalledProjectMembers(a, try Fixture.list(a, &.{ dropped, sibling, keep, wildcard, "!other/wild-*" ++ ext }), kind, true);
        try t.expectEqual(@as(usize, 1), disjoint.len);
        try t.expectEqualStrings(keep, disjoint[0]);
        const without_plus = try parseInstalledProjectMembers(a, try Fixture.list(a, &.{ forced, wildcard, minus_forced }), kind, true);
        try t.expectEqual(@as(usize, 0), without_plus.len);
        const exhausted = try parseInstalledProjectMembers(a, try Fixture.list(a, &.{ restore_first, forced, wildcard, plus_forced, minus_forced }), kind, true);
        try t.expectEqual(@as(usize, 0), exhausted.len);

        const refusals = [_]struct { terms: []const []const u8, failure: anyerror }{
            .{ .terms = &.{wildcard}, .failure = invalid },
            .{ .terms = &.{ keep, wildcard }, .failure = invalid },
            .{ .terms = &.{ dropped, "!" ++ parent ++ "WILD-*" ++ ext }, .failure = invalid },
            .{ .terms = &.{ dropped, wildcard, wildcard }, .failure = duplicate },
            .{ .terms = &.{ dropped, wildcard, "!" ++ parent ++ "*" ++ ext }, .failure = duplicate },
            .{ .terms = &.{ dropped, wildcard, "!" ++ dropped }, .failure = duplicate },
            .{ .terms = &.{ forced, wildcard, minus_forced, minus_forced }, .failure = duplicate },
            .{ .terms = &.{ forced, "!" ++ forced, minus_forced }, .failure = duplicate },
            .{ .terms = &.{ forced, wildcard, "+" ++ keep }, .failure = invalid_path },
            .{ .terms = &.{ dropped, "!*" ++ ext }, .failure = invalid_path },
            .{ .terms = &.{ dropped, "!" ++ parent ++ "**/*" ++ ext }, .failure = invalid_path },
            .{ .terms = &.{ dropped, "!" ++ parent ++ "*/*" ++ ext }, .failure = invalid_path },
            .{ .terms = &.{ dropped, "!" ++ parent ++ "wild?*" ++ ext }, .failure = invalid_path },
            .{ .terms = &.{ dropped, "!" ++ parent ++ "wild-*x*" ++ ext }, .failure = invalid_path },
            .{ .terms = &.{ dropped, "!./" ++ parent ++ "*" ++ ext }, .failure = invalid_path },
            .{ .terms = &.{ dropped, "!../" ++ parent ++ "*" ++ ext }, .failure = invalid_path },
            .{ .terms = &.{ dropped, "!" ++ parent ++ "*/" }, .failure = invalid_path },
            .{ .terms = &.{ dropped, "!" ++ parent ++ "*[abc]" ++ ext }, .failure = invalid_path },
            .{ .terms = &.{ dropped, "!" ++ parent ++ "*" }, .failure = invalid_path },
            .{ .terms = &.{ dropped, "!" ++ parent ++ "*" ++ (if (kind == .palette) ".md" else ".json") }, .failure = invalid_path },
            .{ .terms = &.{ dropped, "+" ++ parent ++ "*" ++ ext }, .failure = invalid_path },
        };
        for (refusals) |example| try t.expectError(example.failure, parseInstalledProjectMembers(a, try Fixture.list(a, example.terms), kind, true));
        if (kind == .skill) {
            const marker = "skills/example/SKILL.md";
            const marker_pattern = "!skills/example/*" ++ ".md";
            try t.expectError(duplicate, parseInstalledProjectMembers(a, try Fixture.list(a, &.{ marker, marker_pattern, "-skills/example" }), .skill, true));
            try t.expectError(duplicate, parseInstalledProjectMembers(a, try Fixture.list(a, &.{ marker, marker_pattern, "!" ++ marker }), .skill, true));
            const empty_marker = try parseInstalledProjectMembers(a, try Fixture.list(a, &.{ marker, marker_pattern, "+" ++ marker, "-" ++ marker }), .skill, true);
            try t.expectEqual(@as(usize, 0), empty_marker.len);
        }
    }
}
test "held project skill exclusions match only one immediate listed marker parent" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = fixture_base;
    const base = cwd ++ std.fs.path.sep_str ++ ".pi";
    const row: packages.Package = .{ .name = "marker-parent", .path = base ++ std.fs.path.sep_str ++ "bundle" };
    const lists = [_][]const u8{
        "[\"skills/review/SKILL.md\",\"skills/review-extra/SKILL.md\",\"skills/review/examples/SKILL.md\",\"skills/review/ordinary.md\",\"-skills/review\"]",
        "[\"-./skills/review\",\"skills/review/SKILL.md\",\"skills/review-extra/SKILL.md\",\"skills/review/examples/SKILL.md\",\"skills/review/ordinary.md\"]",
    };
    for (lists) |list| {
        const raw = try std.fmt.allocPrint(a, "{{\"packages\":[{{\"source\":\"./bundle\",\"skills\":{s}}}]}}", .{list});
        const settings = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
        const policy = try compileProjectPackagePolicyProjection(a, settings, cwd, &.{row}, null, false, base);
        const members = projectMemberFilters(policy.installed, row.path).?.skills.?;
        try t.expectEqual(@as(usize, 3), members.len);
        try t.expectEqualStrings("skills/review-extra/SKILL.md", members[0]);
        try t.expectEqualStrings("skills/review/examples/SKILL.md", members[1]);
        try t.expectEqualStrings("skills/review/ordinary.md", members[2]);
    }
    const empty = try std.json.parseFromSliceLeaky(std.json.Value, a, "[\"skills/review/SKILL.md\",\"-skills/review\"]", .{});
    try t.expectEqual(@as(usize, 0), (try parseInstalledProjectMembers(a, empty, .skill, true)).len);
    // A collision is only lexical here. A real directory and file cannot
    // occupy the same path. Its original exact-file meaning wins unchanged.
    const collision = try std.json.parseFromSliceLeaky(std.json.Value, a, "[\"skills/review.md\",\"skills/review.md/SKILL.md\",\"-./skills/review.md\"]", .{});
    const survivor = try parseInstalledProjectMembers(a, collision, .skill, true);
    try t.expectEqual(@as(usize, 1), survivor.len);
    try t.expectEqualStrings("skills/review.md/SKILL.md", survivor[0]);
    const refusals = [_]struct { list: []const u8, failure: anyerror }{
        .{ .list = "[\"-skills/review\"]", .failure = error.InvalidPackageSkillFilter },
        .{ .list = "[\"skills/review/examples/SKILL.md\",\"skills/review/ordinary.md\",\"-skills/review\"]", .failure = error.InvalidPackageSkillFilter },
        .{ .list = "[\"skills/review/SKILL.md\",\"-review\"]", .failure = error.InvalidPackageSkillFilter },
        .{ .list = "[\"skills/review/SKILL.md\",\"-../skills/review\"]", .failure = error.InvalidPackageSkillPath },
        .{ .list = "[\"skills/review/SKILL.md\",\"-skills/review/**\"]", .failure = error.InvalidPackageSkillPath },
        .{ .list = "[\"skills/review/SKILL.md\",\"-skills/review/\"]", .failure = error.InvalidPackageSkillPath },
        .{ .list = "[\"skills/review/SKILL.md\",\"-skills/review\",\"-./skills/review\"]", .failure = error.DuplicatePackageSkillPath },
        .{ .list = "[\"skills/review/SKILL.md\",\"-skills/review\",\"-skills/review/SKILL.md\"]", .failure = error.DuplicatePackageSkillPath },
        .{ .list = "[\"-skills/review/SKILL.md\",\"-skills/review\",\"skills/review/SKILL.md\"]", .failure = error.DuplicatePackageSkillPath },
        .{ .list = "[\"skills/review/SKILL.md\",\"./skills/review/SKILL.md\",\"-skills/review\"]", .failure = error.DuplicatePackageSkillPath },
    };
    for (refusals) |example| {
        const value = try std.json.parseFromSliceLeaky(std.json.Value, a, example.list, .{});
        try t.expectError(example.failure, parseInstalledProjectMembers(a, value, .skill, true));
    }
    // A malformed candidate set cannot silently map one parent twice.
    try t.expectError(error.InvalidPackageSkillFilter, installedSkillMarkerParent(&.{ "skills/review/SKILL.md", "skills/review/SKILL.md" }, "skills/review"));
    try t.expectError(error.InvalidPackageSkillPath, parseInstalledProjectMembers(a, empty, .skill, false));
    try t.expectError(error.InvalidPackageSkillPath, parseMarkdownDenials(a, try std.json.parseFromSliceLeaky(std.json.Value, a, "[\"-skills/review\"]", .{}), true));
}

test "typed project package filters share exact held and compatibility registry identities" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = fixture_base;
    const base = cwd ++ std.fs.path.sep_str ++ ".pi";
    const relative = "./typed-bundle";
    const held: packages.Package = .{ .name = "held-fixture", .path = base ++ std.fs.path.sep_str ++ "typed-bundle" };
    const legacy: packages.Package = .{ .name = "legacy-fixture", .path = cwd ++ std.fs.path.sep_str ++ "typed-bundle" };
    const unrelated: packages.Package = .{ .name = "unrelated-fixture", .path = cwd ++ std.fs.path.sep_str ++ "unrelated" };
    const Record = struct {
        source: []const u8,
        prompts: [1][]const u8 = .{"prompts/picked.md"},
        themes: [1][]const u8 = .{"palettes/picked.json"},
    };
    const Fixture = struct {
        fn decodeRows(alloc: Allocator, entries: []const Record) !std.json.Value {
            const raw = try std.json.Stringify.valueAlloc(alloc, .{ .packages = entries }, .{});
            return std.json.parseFromSliceLeaky(std.json.Value, alloc, raw, .{});
        }

        fn check(alloc: Allocator, settings: std.json.Value, work: []const u8, scope: []const u8, rows: []const packages.Package, expected: []const u8) !void {
            const typed = try compileProjectPackagePolicyProjection(alloc, settings, work, rows, null, true, scope);
            try t.expectEqual(@as(usize, 1), typed.installed.len);
            try t.expectEqualStrings(expected, typed.installed[0].path);
            try t.expectEqualStrings("prompts/picked.md", typed.installed[0].filters.prompts.?[0]);
            const palettes = try compileProjectPaletteFilters(alloc, settings, work, scope, rows);
            try t.expectEqual(@as(usize, 1), palettes.rows.len);
            try t.expectEqualStrings(expected, palettes.rows[0].path);
            try t.expectEqualStrings("palettes/picked.json", palettes.forPath(expected).?[0]);
        }
    };

    const selected = try Fixture.decodeRows(a, &.{.{ .source = relative }});
    try Fixture.check(a, selected, cwd, base, &.{ held, unrelated }, held.path);
    try Fixture.check(a, selected, cwd, base, &.{ legacy, unrelated }, legacy.path);
    for ([_][]const packages.Package{ &.{ held, legacy }, &.{ legacy, held } }) |rows| {
        try t.expectError(error.AmbiguousProjectPackageMemberSource, compileProjectPackagePolicyProjection(a, selected, cwd, rows, null, true, base));
        try t.expectError(error.AmbiguousProjectPackageMemberSource, compileProjectPaletteFilters(a, selected, cwd, base, rows));
    }

    try t.expectError(error.UnregisteredProjectPackageMemberSource, compileProjectPackagePolicyProjection(a, selected, cwd, &.{unrelated}, null, true, base));
    try t.expectError(error.UnregisteredProjectPackageMemberSource, compileProjectPaletteFilters(a, selected, cwd, base, &.{unrelated}));
    try t.expectError(error.UnregisteredProjectPackageMemberSource, compileProjectPackagePolicyProjection(a, selected, cwd, &.{unrelated}, &.{held}, true, base));

    const held_exact = try std.fmt.allocPrint(a, "path:{s}", .{held.path});
    const legacy_exact = try std.fmt.allocPrint(a, "path:{s}", .{legacy.path});
    for ([_]struct { source: []const u8, path: []const u8 }{
        .{ .source = held_exact, .path = held.path },
        .{ .source = legacy_exact, .path = legacy.path },
    }) |row| {
        const exact = try Fixture.decodeRows(a, &.{.{ .source = row.source }});
        try Fixture.check(a, exact, cwd, base, &.{ held, legacy }, row.path);
    }

    for ([_][2]Record{
        .{ .{ .source = relative }, .{ .source = held_exact } },
        .{ .{ .source = held_exact }, .{ .source = relative } },
    }) |entries| {
        const repeated = try Fixture.decodeRows(a, &entries);
        try t.expectError(error.DuplicateProjectPackageMemberSource, compileProjectPackagePolicyProjection(a, repeated, cwd, &.{held}, null, true, base));
        try t.expectError(error.DuplicateProjectPackageMemberSource, compileProjectPaletteFilters(a, repeated, cwd, base, &.{held}));
    }
    // Without any project registrations the previous no-op still applies.
    const no_markdown = try compileProjectPackagePolicyProjection(a, selected, cwd, &.{}, null, true, base);
    try t.expectEqual(@as(usize, 0), no_markdown.installed.len);
    const no_palettes = try compileProjectPaletteFilters(a, selected, cwd, base, &.{});
    try t.expectEqual(@as(usize, 0), no_palettes.rows.len);
    // The typed projection without a held settings scope still has its
    // original pure compatibility interpretation.
    const legacy_plan: RegisteredPlan = .{ .project = &.{ held, legacy } };
    const old_projection = try projectPoliciesFromSettingsWithPalettes(a, selected, cwd, legacy_plan);
    try t.expectEqualStrings(legacy.path, old_projection.installed[0].path);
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

test "trusted project palette deltas subtract only exact retained typed personal members" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const personal_path = if (builtin.os.tag == .windows) "C:\\fixture\\personal" else "/fixture/personal";
    const project_path = if (builtin.os.tag == .windows) "C:\\fixture\\project" else "/fixture/project";
    const source = try std.fmt.allocPrint(a, "path:{s}", .{personal_path});
    const installed: packages.Package = .{ .name = "project-package", .path = project_path };
    const personal: packages.Package = .{ .name = "personal-package", .path = personal_path };
    const inherited = [_][]const u8{ "themes/remove.json", "themes/keep.json" };
    const plan: RegisteredPlan = .{
        .project = &.{installed},
        .user = &.{personal},
        .personal_filters = &.{.{ .path = personal_path, .members = &inherited, .exact_registry_path = true }},
    };
    const Fixture = struct {
        const Entry = struct { source: []const u8, autoload: bool = false, themes: []const []const u8 };

        fn settings(alloc: Allocator, rows: []const Entry) !std.json.Value {
            const json = try std.json.Stringify.valueAlloc(alloc, .{ .packages = rows }, .{});
            return std.json.parseFromSliceLeaky(std.json.Value, alloc, json, .{});
        }

        fn rejected(alloc: Allocator, value: std.json.Value, cwd: []const u8, selected: RegisteredPlan, wanted: anyerror) !void {
            try t.expectError(wanted, projectPaletteFiltersFromPlan(alloc, value, cwd, selected));
            try t.expectError(wanted, projectPoliciesFromSettingsWithPalettes(alloc, value, cwd, selected));
        }
    };

    const partial = try Fixture.settings(a, &.{.{ .source = source, .themes = &.{"-./themes/remove.json"} }});
    const palette = try projectPaletteFiltersFromPlan(a, partial, project_path, plan);
    const narrowed = palette.forPersonalPath(plan, personal_path).?;
    try t.expectEqual(@as(usize, 1), narrowed.len);
    try t.expectEqualStrings(inherited[1], narrowed[0]);
    try t.expect(palette.forPath(personal_path) == null);
    const combined = try projectPoliciesFromSettingsWithPalettes(a, partial, project_path, plan);
    try t.expectEqual(@as(usize, 0), combined.installed.len);
    try t.expectEqual(@as(usize, 0), combined.personalDenials(personal_path).skills.len);
    try t.expectEqual(@as(usize, 0), combined.personalDenials(personal_path).prompts.len);
    try t.expect(!combined.hasPaletteMembers(personal_path));
    try t.expectEqual(@as(usize, 2), plan.personalPaletteMembers(personal_path).?.len);

    const complete = try Fixture.settings(a, &.{.{ .source = source, .themes = &.{ "-themes/remove.json", "-themes/keep.json" } }});
    const empty = try projectPaletteFiltersFromPlan(a, complete, project_path, plan);
    try t.expectEqual(@as(usize, 0), empty.forPersonalPath(plan, personal_path).?.len);
    _ = try projectPoliciesFromSettingsWithPalettes(a, complete, project_path, plan);
    const no_delta = try Fixture.settings(a, &.{.{ .source = source, .themes = &.{} }});
    const unchanged = try projectPaletteFiltersFromPlan(a, no_delta, project_path, plan);
    try t.expectEqual(@as(usize, 2), unchanged.forPersonalPath(plan, personal_path).?.len);

    try t.expectError(error.UnsupportedProjectPackageMemberField, projectPoliciesFromSettings(a, partial, project_path, plan));
    try t.expectError(error.UnsupportedProjectPackageMemberField, projectPaletteFiltersFromSettings(a, partial, project_path, plan.project));
    for ([_][]const u8{ "themes/remove.json", "+themes/remove.json", "-themes/unselected.json", "-themes/REMOVE.json" }) |invalid_member| {
        const invalid = try Fixture.settings(a, &.{.{ .source = source, .themes = &.{invalid_member} }});
        try Fixture.rejected(a, invalid, project_path, plan, error.InvalidPackagePaletteFilter);
    }
    const duplicate_members = try Fixture.settings(a, &.{.{ .source = source, .themes = &.{ "-themes/remove.json", "-./themes/remove.json" } }});
    try Fixture.rejected(a, duplicate_members, project_path, plan, error.DuplicatePackagePalettePath);
    const duplicate_source = try Fixture.settings(a, &.{
        .{ .source = source, .themes = &.{"-themes/remove.json"} },
        .{ .source = source, .themes = &.{"-themes/keep.json"} },
    });
    try Fixture.rejected(a, duplicate_source, project_path, plan, error.DuplicateProjectPackageMemberSource);

    var untyped = plan;
    untyped.personal_filters = &.{};
    try Fixture.rejected(a, partial, project_path, untyped, error.ProjectPackageDeltaRequiresTypedMembers);
    var unbound = plan;
    unbound.user = &.{};
    try Fixture.rejected(a, partial, project_path, unbound, error.UnboundPersonalPackageDelta);
    var shadowed = plan;
    shadowed.project = &.{personal};
    shadowed.user = &.{};
    try Fixture.rejected(a, partial, project_path, shadowed, error.UnsupportedProjectPackageMemberField);

    const wrong_mode = try Fixture.settings(a, &.{.{ .source = source, .autoload = true, .themes = &.{"-themes/remove.json"} }});
    try Fixture.rejected(a, wrong_mode, project_path, plan, error.UnsupportedProjectPackageAutoload);
    const relative = try Fixture.settings(a, &.{.{ .source = "./personal", .themes = &.{"-themes/remove.json"} }});
    try Fixture.rejected(a, relative, project_path, plan, error.UnsupportedProjectPackageMemberSource);
}

test "held raw absolute personal package delta keeps both projections subtract-only" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sep = std.fs.path.sep_str;
    const cwd = fixture_base ++ sep ++ "work";
    const base = cwd ++ sep ++ ".pi";
    const personal: packages.Package = .{ .name = "retained-fixture", .path = fixture_base ++ sep ++ "personal" };
    const other: packages.Package = .{ .name = "other-fixture", .path = fixture_base ++ sep ++ "other" };
    const skill_names = [_][]const u8{ "skills/drop.md", "skills/keep.md" };
    const prompt_names = [_][]const u8{ "prompts/drop.md", "prompts/keep.md" };
    const palette_names = [_][]const u8{ "themes/drop.json", "themes/keep.json" };
    const source = try std.fmt.allocPrint(a, "path:{s}", .{personal.path});
    const plan: RegisteredPlan = .{
        .user = &.{ personal, other },
        .personal_filters = &.{.{
            .path = personal.path,
            .members = &palette_names,
            .skill_members = &skill_names,
            .prompt_members = &prompt_names,
            .exact_registry_path = true,
        }},
    };
    const Fixture = struct {
        const Entry = struct {
            source: []const u8,
            autoload: bool = false,
            skills: ?[]const []const u8 = &.{"-skills/drop.md"},
            prompts: ?[]const []const u8 = &.{"-./prompts/drop.md"},
            themes: []const []const u8 = &.{"-themes/drop.json"},
        };

        fn settings(alloc: Allocator, entries: []const Entry) !std.json.Value {
            const raw = try std.json.Stringify.valueAlloc(alloc, .{ .packages = entries }, .{ .emit_null_optional_fields = false });
            return std.json.parseFromSliceLeaky(std.json.Value, alloc, raw, .{});
        }

        fn reject(alloc: Allocator, value: std.json.Value, work: []const u8, scope: ?[]const u8, selected: RegisteredPlan, failure: anyerror) !void {
            try t.expectError(failure, compileProjectPackagePolicyWithPlan(alloc, value, work, selected.project, selected.user, true, scope, selected));
            try t.expectError(failure, projectPaletteFilterProjection(alloc, value, work, scope, selected.project, selected));
        }
    };

    // Exactly the same retained row and member denial result for both
    // spellings. A second retained identity is unaffected.
    for ([_][]const u8{ source, personal.path }) |spelling| {
        const value = try Fixture.settings(a, &.{.{ .source = spelling }});
        const policy = try compileProjectPackagePolicyWithPlan(a, value, cwd, plan.project, plan.user, true, base, plan);
        try t.expectEqual(@as(usize, 0), policy.installed.len);
        try t.expectEqual(@as(usize, 1), policy.personal.len);
        try t.expectEqualStrings(personal.path, policy.personal[0].path);
        try t.expectEqualStrings(skill_names[0], policy.personalDenials(personal.path).skills[0]);
        try t.expectEqualStrings(prompt_names[0], policy.personalDenials(personal.path).prompts[0]);
        try t.expectEqual(@as(usize, 0), policy.personalDenials(other.path).skills.len);
        try t.expectEqual(@as(usize, 0), policy.personalDenials(other.path).prompts.len);
        try t.expect(!policy.hasPaletteMembers(personal.path));
        const palette = try projectPaletteFilterProjection(a, value, cwd, base, plan.project, plan);
        try t.expect(palette.forPath(personal.path) == null);
        try t.expectEqual(@as(usize, 1), palette.forPersonalPath(plan, personal.path).?.len);
        try t.expectEqualStrings(palette_names[1], palette.forPersonalPath(plan, personal.path).?[0]);
        try t.expect(palette.forPersonalPath(plan, other.path) == null);
    }
    const omitted = try Fixture.settings(a, &.{.{ .source = personal.path, .skills = null, .prompts = null, .themes = &.{} }});
    const no_denials = try compileProjectPackagePolicyWithPlan(a, omitted, cwd, plan.project, plan.user, true, base, plan);
    try t.expectEqual(@as(usize, 0), no_denials.personalDenials(personal.path).skills.len);
    try t.expectEqual(@as(usize, 0), no_denials.personalDenials(personal.path).prompts.len);
    try t.expectEqual(@as(usize, 2), (try projectPaletteFilterProjection(a, omitted, cwd, base, plan.project, plan)).forPersonalPath(plan, personal.path).?.len);
    const complete = try Fixture.settings(a, &.{.{ .source = personal.path, .themes = &.{ "-themes/drop.json", "-themes/keep.json" } }});
    try t.expectEqual(@as(usize, 0), (try projectPaletteFilterProjection(a, complete, cwd, base, plan.project, plan)).forPersonalPath(plan, personal.path).?.len);
    _ = try compileProjectPackagePolicyWithPlan(a, complete, cwd, plan.project, plan.user, true, base, plan);
    try t.expectEqual(@as(usize, 2), plan.personalPaletteMembers(personal.path).?.len);

    const raw = try Fixture.settings(a, &.{.{ .source = personal.path }});
    for ([_]?[]const u8{ null, cwd, base ++ "-other" }) |wrong_base| {
        try Fixture.reject(a, raw, cwd, wrong_base, plan, error.UnsupportedProjectPackageMemberSource);
    }
    // The established exact path: compatibility lane is not held-base-only.
    const old = try Fixture.settings(a, &.{.{ .source = source }});
    _ = try projectPoliciesFromSettingsWithPalettes(a, old, cwd, plan);
    _ = try projectPaletteFiltersFromPlan(a, old, cwd, plan);

    for ([_][]const u8{ "../../personal", "./personal", "personal", "vendor/pkg", cwd ++ sep ++ ".." ++ sep ++ "personal" }) |invalid| {
        try Fixture.reject(a, try Fixture.settings(a, &.{.{ .source = invalid }}), cwd, base, plan, error.UnsupportedProjectPackageMemberSource);
    }
    // These one-parent spellings name CWD children, not the existing
    // sibling personal row. No fallback or additional traversal is allowed.
    try Fixture.reject(a, try Fixture.settings(a, &.{.{ .source = "../personal" }}), cwd, base, plan, error.UnboundPersonalPackageDelta);
    try Fixture.reject(a, try Fixture.settings(a, &.{.{ .source = "..\\personal" }}), cwd, base, plan, if (builtin.os.tag == .windows) error.UnboundPersonalPackageDelta else error.UnsupportedProjectPackageMemberSource);
    for ([_][]const u8{ fixture_base ++ sep ++ "unknown", fixture_base ++ sep ++ "Personal" }) |unbound| {
        try Fixture.reject(a, try Fixture.settings(a, &.{.{ .source = unbound }}), cwd, base, plan, error.UnboundPersonalPackageDelta);
    }
    for ([_][2][]const u8{ .{ source, personal.path }, .{ personal.path, source }, .{ personal.path, personal.path } }) |pair| {
        const duplicate = try Fixture.settings(a, &.{ .{ .source = pair[0] }, .{ .source = pair[1] } });
        try Fixture.reject(a, duplicate, cwd, base, plan, error.DuplicateProjectPackageMemberSource);
    }
    const mode = try Fixture.settings(a, &.{.{ .source = personal.path, .autoload = true }});
    try Fixture.reject(a, mode, cwd, base, plan, error.UnsupportedProjectPackageAutoload);
    for ([_][]const u8{ "themes/drop.json", "+themes/drop.json", "!themes/unlisted.json", "-themes/unlisted.json" }) |member| {
        try Fixture.reject(a, try Fixture.settings(a, &.{.{ .source = personal.path, .themes = &.{member} }}), cwd, base, plan, error.InvalidPackagePaletteFilter);
    }
    try Fixture.reject(a, try Fixture.settings(a, &.{.{ .source = personal.path, .themes = &.{"-themes/*.json"} }}), cwd, base, plan, error.InvalidPackagePalettePath);
    var withheld = plan;
    withheld.user = &.{other};
    try Fixture.reject(a, raw, cwd, base, withheld, error.UnboundPersonalPackageDelta);
    var untyped = plan;
    untyped.personal_filters = &.{};
    try Fixture.reject(a, raw, cwd, base, untyped, error.ProjectPackageDeltaRequiresTypedMembers);
    var disabled = personal;
    disabled.skills_enabled = false;
    disabled.prompts_enabled = false;
    var shadowed = withheld;
    shadowed.project = &.{disabled};
    try Fixture.reject(a, raw, cwd, base, shadowed, error.UnsupportedProjectPackageMemberField);
}

test "held personal bang subtractions require exact retained typed members in every category" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sep = std.fs.path.sep_str;
    const cwd = fixture_base ++ sep ++ "work";
    const base = cwd ++ sep ++ ".pi";
    const personal: packages.Package = .{ .name = "personal", .path = fixture_base ++ sep ++ "personal" };
    const skill = "skills/drop.md";
    const prompt = "prompts/drop.md";
    const palette = "themes/drop.json";
    const skill_names = [_][]const u8{ "skills/keep.md", skill, "skills/second.md" };
    const prompt_names = [_][]const u8{ "prompts/keep.md", prompt, "prompts/second.md" };
    const palette_names = [_][]const u8{ "themes/keep.json", palette, "themes/second.json" };
    const source = try std.fmt.allocPrint(a, "path:{s}", .{personal.path});
    const plan: RegisteredPlan = .{
        .user = &.{personal},
        .personal_filters = &.{.{
            .path = personal.path,
            .skill_members = &skill_names,
            .prompt_members = &prompt_names,
            .members = &palette_names,
            .exact_registry_path = true,
        }},
    };
    const Fixture = struct {
        const Entry = struct {
            source: []const u8,
            autoload: bool = false,
            skills: ?[]const []const u8 = null,
            prompts: ?[]const []const u8 = null,
            themes: ?[]const []const u8 = null,
        };

        fn settings(alloc: Allocator, entry: Entry) !std.json.Value {
            const raw = try std.json.Stringify.valueAlloc(alloc, .{ .packages = [_]Entry{entry} }, .{ .emit_null_optional_fields = false });
            return std.json.parseFromSliceLeaky(std.json.Value, alloc, raw, .{});
        }

        fn combined(alloc: Allocator, value: std.json.Value, work: []const u8, scope: ?[]const u8, selected: RegisteredPlan, palettes: bool) !ProjectPackagePolicies {
            return compileProjectPackagePolicyWithPlan(alloc, value, work, selected.project, selected.user, palettes, scope, selected);
        }

        fn colors(alloc: Allocator, value: std.json.Value, work: []const u8, scope: ?[]const u8, selected: RegisteredPlan) !ProjectPaletteFilters {
            return projectPaletteFilterProjection(alloc, value, work, scope, selected.project, selected);
        }
    };

    // Subtract the same known explicit members with either admissible source
    // identity and either normalized literal spelling, retaining owner order.
    for ([_][]const u8{ source, personal.path }) |identity| {
        for ([_][]const u8{ "!", "!./" }) |marker| {
            const skills = try std.fmt.allocPrint(a, "{s}{s}", .{ marker, skill });
            const prompts = try std.fmt.allocPrint(a, "{s}{s}", .{ marker, prompt });
            const themes = try std.fmt.allocPrint(a, "{s}{s}", .{ marker, palette });
            const value = try Fixture.settings(a, .{ .source = identity, .skills = &.{skills}, .prompts = &.{prompts}, .themes = &.{themes} });
            const policy = try Fixture.combined(a, value, cwd, base, plan, true);
            try t.expectEqual(@as(usize, 0), policy.installed.len);
            try t.expectEqual(@as(usize, 1), policy.personal.len);
            try t.expectEqualStrings(personal.path, policy.personal[0].path);
            const denied = policy.personalDenials(personal.path);
            try t.expectEqual(@as(usize, 1), denied.skills.len);
            try t.expectEqual(@as(usize, 1), denied.prompts.len);
            try t.expectEqualStrings(skill, denied.skills[0]);
            try t.expectEqualStrings(prompt, denied.prompts[0]);
            const colors = (try Fixture.colors(a, value, cwd, base, plan)).forPersonalPath(plan, personal.path).?;
            try t.expectEqual(@as(usize, 2), colors.len);
            try t.expectEqualStrings(palette_names[0], colors[0]);
            try t.expectEqualStrings(palette_names[2], colors[1]);

            // A Markdown-only opted-in caller does not need palette authority.
            const markdown = try Fixture.settings(a, .{ .source = identity, .skills = &.{skills}, .prompts = &.{prompts} });
            const markdown_denials = (try Fixture.combined(a, markdown, cwd, base, plan, false)).personalDenials(personal.path);
            try t.expectEqualStrings(skill, markdown_denials.skills[0]);
            try t.expectEqualStrings(prompt, markdown_denials.prompts[0]);
        }
    }
    for ([_][]const []const u8{ &.{ "!" ++ palette, "-themes/second.json" }, &.{ "-themes/second.json", "!./" ++ palette } }) |patterns| {
        const mixed = try Fixture.settings(a, .{ .source = source, .themes = patterns });
        _ = try Fixture.combined(a, mixed, cwd, base, plan, true);
        const colors = (try Fixture.colors(a, mixed, cwd, base, plan)).forPersonalPath(plan, personal.path).?;
        try t.expectEqual(@as(usize, 1), colors.len);
        try t.expectEqualStrings(palette_names[0], colors[0]);
    }
    const full = try Fixture.settings(a, .{ .source = source, .themes = &.{ "!themes/keep.json", "-" ++ palette, "!./themes/second.json" } });
    _ = try Fixture.combined(a, full, cwd, base, plan, true);
    try t.expectEqual(@as(usize, 0), (try Fixture.colors(a, full, cwd, base, plan)).forPersonalPath(plan, personal.path).?.len);
    try t.expectEqual(@as(usize, 3), plan.personalPaletteMembers(personal.path).?.len);

    // Normalized duplicates of the same member cannot be hidden by changing
    // either the sign or the single portable dot spelling, in either order.
    for ([_][2][]const u8{ .{ "!", "-./" }, .{ "-./", "!" }, .{ "!./", "!" }, .{ "!", "!" } }) |markers| {
        var skill_pair: [2][]const u8 = undefined;
        var prompt_pair: [2][]const u8 = undefined;
        var palette_pair: [2][]const u8 = undefined;
        for (markers, 0..) |marker, i| {
            skill_pair[i] = try std.fmt.allocPrint(a, "{s}{s}", .{ marker, skill });
            prompt_pair[i] = try std.fmt.allocPrint(a, "{s}{s}", .{ marker, prompt });
            palette_pair[i] = try std.fmt.allocPrint(a, "{s}{s}", .{ marker, palette });
        }
        const skills = try Fixture.settings(a, .{ .source = source, .skills = &skill_pair });
        try t.expectError(error.DuplicatePackageSkillPath, Fixture.combined(a, skills, cwd, base, plan, false));
        const prompts = try Fixture.settings(a, .{ .source = source, .prompts = &prompt_pair });
        try t.expectError(error.DuplicatePackagePromptPath, Fixture.combined(a, prompts, cwd, base, plan, false));
        const themes = try Fixture.settings(a, .{ .source = source, .themes = &palette_pair });
        try t.expectError(error.DuplicatePackagePalettePath, Fixture.combined(a, themes, cwd, base, plan, true));
        try t.expectError(error.DuplicatePackagePalettePath, Fixture.colors(a, themes, cwd, base, plan));
    }

    for ([_][]const u8{ "!skills/DROP.md", "!skills/unselected.md", "!" ++ prompt, "+" ++ skill }) |member| {
        const value = try Fixture.settings(a, .{ .source = source, .skills = &.{member} });
        try t.expectError(error.InvalidPackageSkillFilter, Fixture.combined(a, value, cwd, base, plan, false));
    }
    for ([_][]const u8{ "!prompts/DROP.md", "!prompts/unselected.md", "!" ++ skill, "+" ++ prompt }) |member| {
        const value = try Fixture.settings(a, .{ .source = source, .prompts = &.{member} });
        try t.expectError(error.InvalidPackagePromptFilter, Fixture.combined(a, value, cwd, base, plan, false));
    }
    for ([_][]const u8{ "!themes/DROP.json", "!themes/unselected.json", "+" ++ palette }) |member| {
        const value = try Fixture.settings(a, .{ .source = source, .themes = &.{member} });
        try t.expectError(error.InvalidPackagePaletteFilter, Fixture.combined(a, value, cwd, base, plan, true));
        try t.expectError(error.InvalidPackagePaletteFilter, Fixture.colors(a, value, cwd, base, plan));
    }
    for ([_][]const u8{ "!skills/**.md", "!././skills/drop.md", "!../skills/drop.md" }) |member| {
        const value = try Fixture.settings(a, .{ .source = source, .skills = &.{member} });
        try t.expectError(error.InvalidPackageSkillPath, Fixture.combined(a, value, cwd, base, plan, false));
    }
    for ([_][]const u8{ "!prompts/**.md", "!././prompts/drop.md", "!../prompts/drop.md" }) |member| {
        const value = try Fixture.settings(a, .{ .source = source, .prompts = &.{member} });
        try t.expectError(error.InvalidPackagePromptPath, Fixture.combined(a, value, cwd, base, plan, false));
    }
    for ([_][]const u8{ "!themes/**.json", "!././themes/drop.json", "!../themes/drop.json" }) |member| {
        const value = try Fixture.settings(a, .{ .source = source, .themes = &.{member} });
        try t.expectError(error.InvalidPackagePalettePath, Fixture.combined(a, value, cwd, base, plan, true));
        try t.expectError(error.InvalidPackagePalettePath, Fixture.colors(a, value, cwd, base, plan));
    }

    const skill_delta = try Fixture.settings(a, .{ .source = source, .skills = &.{"!" ++ skill} });
    const prompt_delta = try Fixture.settings(a, .{ .source = source, .prompts = &.{"!" ++ prompt} });
    const palette_delta = try Fixture.settings(a, .{ .source = source, .themes = &.{"!" ++ palette} });
    for ([_]?[]const u8{ null, cwd, base ++ "-other" }) |wrong_base| {
        try t.expectError(error.InvalidPackageSkillFilter, Fixture.combined(a, skill_delta, cwd, wrong_base, plan, false));
        try t.expectError(error.InvalidPackagePromptFilter, Fixture.combined(a, prompt_delta, cwd, wrong_base, plan, false));
        try t.expectError(error.InvalidPackagePaletteFilter, Fixture.combined(a, palette_delta, cwd, wrong_base, plan, true));
        try t.expectError(error.InvalidPackagePaletteFilter, Fixture.colors(a, palette_delta, cwd, wrong_base, plan));
    }
    var untyped = plan;
    untyped.personal_filters = &.{};
    var withheld = plan;
    withheld.user = &.{};
    var disabled = personal;
    disabled.skills_enabled = false;
    disabled.prompts_enabled = false;
    var shadowed = withheld;
    shadowed.project = &.{disabled};
    for ([_]struct { selected: RegisteredPlan, failure: anyerror }{
        .{ .selected = untyped, .failure = error.ProjectPackageDeltaRequiresTypedMembers },
        .{ .selected = withheld, .failure = error.UnboundPersonalPackageDelta },
        .{ .selected = shadowed, .failure = error.UnsupportedProjectPackageMemberField },
    }) |attempt| {
        try t.expectError(attempt.failure, Fixture.combined(a, skill_delta, cwd, base, attempt.selected, false));
        try t.expectError(attempt.failure, Fixture.combined(a, prompt_delta, cwd, base, attempt.selected, false));
        try t.expectError(attempt.failure, Fixture.combined(a, palette_delta, cwd, base, attempt.selected, true));
        try t.expectError(attempt.failure, Fixture.colors(a, palette_delta, cwd, base, attempt.selected));
    }
    // A retained bare filename is valid in the prior minus lane but is
    // outside the bounded bang spelling, even with a portable dot prefix.
    var bare_plan = plan;
    bare_plan.personal_filters = &.{.{
        .path = personal.path,
        .members = &.{"color.json"},
        .skill_members = &.{"skill.md"},
        .prompt_members = &.{"prompt.md"},
        .exact_registry_path = true,
    }};
    for ([_][]const u8{ "!", "!./" }) |marker| {
        const skill_name = try std.fmt.allocPrint(a, "{s}skill.md", .{marker});
        const prompt_name = try std.fmt.allocPrint(a, "{s}prompt.md", .{marker});
        const theme_name = try std.fmt.allocPrint(a, "{s}color.json", .{marker});
        const bare_skill = try Fixture.settings(a, .{ .source = source, .skills = &.{skill_name} });
        const bare_prompt = try Fixture.settings(a, .{ .source = source, .prompts = &.{prompt_name} });
        const bare_theme = try Fixture.settings(a, .{ .source = source, .themes = &.{theme_name} });
        try t.expectError(error.InvalidPackageSkillFilter, Fixture.combined(a, bare_skill, cwd, base, bare_plan, false));
        try t.expectError(error.InvalidPackagePromptFilter, Fixture.combined(a, bare_prompt, cwd, base, bare_plan, false));
        try t.expectError(error.InvalidPackagePaletteFilter, Fixture.combined(a, bare_theme, cwd, base, bare_plan, true));
        try t.expectError(error.InvalidPackagePaletteFilter, Fixture.colors(a, bare_theme, cwd, base, bare_plan));
    }
    for ([_][]const u8{ "-", "-./" }) |marker| {
        const skill_name = try std.fmt.allocPrint(a, "{s}skill.md", .{marker});
        const prompt_name = try std.fmt.allocPrint(a, "{s}prompt.md", .{marker});
        const theme_name = try std.fmt.allocPrint(a, "{s}color.json", .{marker});
        const bare_minus = try Fixture.settings(a, .{ .source = source, .skills = &.{skill_name}, .prompts = &.{prompt_name}, .themes = &.{theme_name} });
        for ([_]?[]const u8{ null, base }) |scope| {
            const denied = (try Fixture.combined(a, bare_minus, cwd, scope, bare_plan, true)).personalDenials(personal.path);
            try t.expectEqual(@as(usize, 1), denied.skills.len);
            try t.expectEqual(@as(usize, 1), denied.prompts.len);
            try t.expectEqualStrings("skill.md", denied.skills[0]);
            try t.expectEqualStrings("prompt.md", denied.prompts[0]);
            try t.expectEqual(@as(usize, 0), (try Fixture.colors(a, bare_minus, cwd, scope, bare_plan)).forPersonalPath(bare_plan, personal.path).?.len);
        }
    }

    // Empty typed lists are not a wildcard membership proof.
    var empty = plan;
    empty.personal_filters = &.{.{ .path = personal.path, .members = &.{}, .skill_members = &.{}, .prompt_members = &.{}, .exact_registry_path = true }};
    try t.expectError(error.InvalidPackageSkillFilter, Fixture.combined(a, skill_delta, cwd, base, empty, false));
    try t.expectError(error.InvalidPackagePromptFilter, Fixture.combined(a, prompt_delta, cwd, base, empty, false));
    try t.expectError(error.InvalidPackagePaletteFilter, Fixture.combined(a, palette_delta, cwd, base, empty, true));
    try t.expectError(error.InvalidPackagePaletteFilter, Fixture.colors(a, palette_delta, cwd, base, empty));
}

test "held personal final filename wildcards expand only inherited typed members" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sep = std.fs.path.sep_str;
    const cwd = fixture_base ++ sep ++ "work";
    const base = cwd ++ sep ++ ".pi";
    const personal: packages.Package = .{ .name = "personal", .path = fixture_base ++ sep ++ "personal" };
    const source = try std.fmt.allocPrint(a, "path:{s}", .{personal.path});
    // Interleave two matching names with a case-distinct leaf, a nested
    // sibling, and a same basename under a different literal parent.
    const skills = [_][]const u8{ "skills/keep.md", "skills/pick.md", "skills/Pick-case.md", "skills/pick-two.md", "skills/nested/pick.md", "other/pick.md" };
    const prompts = [_][]const u8{ "prompts/keep.md", "prompts/pick.md", "prompts/Pick-case.md", "prompts/pick-two.md", "prompts/nested/pick.md", "other/pick.md" };
    const themes = [_][]const u8{ "themes/keep.json", "themes/pick.json", "themes/Pick-case.json", "themes/pick-two.json", "themes/nested/pick.json", "other/pick.json" };
    const plan: RegisteredPlan = .{
        .user = &.{personal},
        .personal_filters = &.{.{ .path = personal.path, .skill_members = &skills, .prompt_members = &prompts, .members = &themes, .exact_registry_path = true }},
    };
    const Fixture = struct {
        const Entry = struct {
            source: []const u8,
            autoload: bool = false,
            skills: ?[]const []const u8 = null,
            prompts: ?[]const []const u8 = null,
            themes: ?[]const []const u8 = null,
        };

        fn settings(alloc: Allocator, entry: Entry) !std.json.Value {
            const raw = try std.json.Stringify.valueAlloc(alloc, .{ .packages = [_]Entry{entry} }, .{ .emit_null_optional_fields = false });
            return std.json.parseFromSliceLeaky(std.json.Value, alloc, raw, .{});
        }

        fn combined(alloc: Allocator, value: std.json.Value, work: []const u8, scope: ?[]const u8, selected: RegisteredPlan, palettes: bool) !ProjectPackagePolicies {
            return compileProjectPackagePolicyWithPlan(alloc, value, work, selected.project, selected.user, palettes, scope, selected);
        }

        fn colors(alloc: Allocator, value: std.json.Value, work: []const u8, scope: ?[]const u8, selected: RegisteredPlan) !ProjectPaletteFilters {
            return projectPaletteFilterProjection(alloc, value, work, scope, selected.project, selected);
        }

        fn equalNames(expected: []const []const u8, actual: []const []const u8) !void {
            try t.expectEqual(expected.len, actual.len);
            for (expected, actual) |want, got| try t.expectEqualStrings(want, got);
        }
    };

    for ([_][]const u8{ source, personal.path }) |identity| {
        for ([_][]const u8{ "!", "!./" }) |marker| {
            const skill_pattern = try std.fmt.allocPrint(a, "{s}skills/pick*.md", .{marker});
            const prompt_pattern = try std.fmt.allocPrint(a, "{s}prompts/pick*.md", .{marker});
            const theme_pattern = try std.fmt.allocPrint(a, "{s}themes/pick*.json", .{marker});
            const value = try Fixture.settings(a, .{ .source = identity, .skills = &.{skill_pattern}, .prompts = &.{prompt_pattern}, .themes = &.{theme_pattern} });
            const policy = try Fixture.combined(a, value, cwd, base, plan, true);
            try t.expectEqual(@as(usize, 0), policy.installed.len);
            try t.expectEqual(@as(usize, 1), policy.personal.len);
            try t.expectEqualStrings(personal.path, policy.personal[0].path);
            try Fixture.equalNames(&.{ skills[1], skills[3] }, policy.personalDenials(personal.path).skills);
            try Fixture.equalNames(&.{ prompts[1], prompts[3] }, policy.personalDenials(personal.path).prompts);
            const colors = (try Fixture.colors(a, value, cwd, base, plan)).forPersonalPath(plan, personal.path).?;
            try Fixture.equalNames(&.{ themes[0], themes[2], themes[4], themes[5] }, colors);
            try Fixture.equalNames(&themes, plan.personalPaletteMembers(personal.path).?);
            const markdown = try Fixture.settings(a, .{ .source = identity, .skills = &.{skill_pattern}, .prompts = &.{prompt_pattern} });
            const md = try Fixture.combined(a, markdown, cwd, base, plan, false);
            try Fixture.equalNames(&.{ skills[1], skills[3] }, md.personalDenials(personal.path).skills);
            try Fixture.equalNames(&.{ prompts[1], prompts[3] }, md.personalDenials(personal.path).prompts);
        }
    }

    // A disjoint exact minus retains its old semantics in either order.
    for ([_]bool{ false, true }) |reverse| {
        const skill_rules: [2][]const u8 = if (reverse) .{ "-skills/keep.md", "!./skills/pick*.md" } else .{ "!skills/pick*.md", "-./skills/keep.md" };
        const prompt_rules: [2][]const u8 = if (reverse) .{ "-prompts/keep.md", "!./prompts/pick*.md" } else .{ "!prompts/pick*.md", "-./prompts/keep.md" };
        const theme_rules: [2][]const u8 = if (reverse) .{ "-themes/keep.json", "!./themes/pick*.json" } else .{ "!themes/pick*.json", "-./themes/keep.json" };
        const value = try Fixture.settings(a, .{ .source = source, .skills = &skill_rules, .prompts = &prompt_rules, .themes = &theme_rules });
        const denied = (try Fixture.combined(a, value, cwd, base, plan, true)).personalDenials(personal.path);
        const expected_skills: [3][]const u8 = if (reverse) .{ skills[0], skills[1], skills[3] } else .{ skills[1], skills[3], skills[0] };
        const expected_prompts: [3][]const u8 = if (reverse) .{ prompts[0], prompts[1], prompts[3] } else .{ prompts[1], prompts[3], prompts[0] };
        try Fixture.equalNames(&expected_skills, denied.skills);
        try Fixture.equalNames(&expected_prompts, denied.prompts);
        const colors = (try Fixture.colors(a, value, cwd, base, plan)).forPersonalPath(plan, personal.path).?;
        try Fixture.equalNames(&.{ themes[2], themes[4], themes[5] }, colors);
    }
    const exact_nested = try Fixture.settings(a, .{ .source = source, .skills = &.{"!skills/nested/pick*.md"}, .prompts = &.{"!prompts/nested/pick*.md"}, .themes = &.{"!themes/nested/pick*.json"} });
    const nested = (try Fixture.combined(a, exact_nested, cwd, base, plan, true)).personalDenials(personal.path);
    try Fixture.equalNames(&.{skills[4]}, nested.skills);
    try Fixture.equalNames(&.{prompts[4]}, nested.prompts);
    try Fixture.equalNames(&.{ themes[0], themes[1], themes[2], themes[3], themes[5] }, (try Fixture.colors(a, exact_nested, cwd, base, plan)).forPersonalPath(plan, personal.path).?);

    // Every overlap is ambiguous in the subtract-only personal lane: a
    // second wildcard, another literal bang, or a legacy exact minus.
    const Overlap = struct { skill: []const u8, prompt: []const u8, theme: []const u8 };
    for ([_]Overlap{
        .{ .skill = "!./skills/pick*.md", .prompt = "!./prompts/pick*.md", .theme = "!./themes/pick*.json" },
        .{ .skill = "!skills/*two.md", .prompt = "!prompts/*two.md", .theme = "!themes/*two.json" },
        .{ .skill = "!./skills/pick.md", .prompt = "!./prompts/pick.md", .theme = "!./themes/pick.json" },
        .{ .skill = "-./skills/pick-two.md", .prompt = "-./prompts/pick-two.md", .theme = "-./themes/pick-two.json" },
    }) |overlap| {
        for ([_]bool{ false, true }) |reverse| {
            const skill_rules: [2][]const u8 = if (reverse) .{ overlap.skill, "!skills/pick*.md" } else .{ "!skills/pick*.md", overlap.skill };
            const prompt_rules: [2][]const u8 = if (reverse) .{ overlap.prompt, "!prompts/pick*.md" } else .{ "!prompts/pick*.md", overlap.prompt };
            const theme_rules: [2][]const u8 = if (reverse) .{ overlap.theme, "!themes/pick*.json" } else .{ "!themes/pick*.json", overlap.theme };
            const skill_value = try Fixture.settings(a, .{ .source = source, .skills = &skill_rules });
            const prompt_value = try Fixture.settings(a, .{ .source = source, .prompts = &prompt_rules });
            const theme_value = try Fixture.settings(a, .{ .source = source, .themes = &theme_rules });
            try t.expectError(error.DuplicatePackageSkillPath, Fixture.combined(a, skill_value, cwd, base, plan, false));
            try t.expectError(error.DuplicatePackagePromptPath, Fixture.combined(a, prompt_value, cwd, base, plan, false));
            try t.expectError(error.DuplicatePackagePalettePath, Fixture.combined(a, theme_value, cwd, base, plan, true));
            try t.expectError(error.DuplicatePackagePalettePath, Fixture.colors(a, theme_value, cwd, base, plan));
        }
    }

    inline for ([_]InstalledProjectMemberKind{ .skill, .prompt, .palette }) |kind| {
        const parent = switch (kind) {
            .skill => "skills",
            .prompt => "prompts",
            .palette => "themes",
        };
        const upper_parent = switch (kind) {
            .skill => "SKILLS",
            .prompt => "PROMPTS",
            .palette => "THEMES",
        };
        const suffix = if (kind == .palette) ".json" else ".md";
        const wrong_suffix = if (kind == .palette) ".md" else ".json";
        const invalid = switch (kind) {
            .skill => error.InvalidPackageSkillFilter,
            .prompt => error.InvalidPackagePromptFilter,
            .palette => error.InvalidPackagePaletteFilter,
        };
        const path_error = switch (kind) {
            .skill => error.InvalidPackageSkillPath,
            .prompt => error.InvalidPackagePromptPath,
            .palette => error.InvalidPackagePalettePath,
        };
        const malformed = [_][]const u8{
            "!" ++ parent ++ "/**" ++ suffix,
            "!./" ++ parent ++ "/a*b*" ++ suffix,
            "!" ++ parent ++ "/*/pick" ++ suffix,
            "!" ++ parent ++ "/pick?*" ++ suffix,
            "!" ++ parent ++ "/pick*" ++ wrong_suffix,
            "!*.md",
            "!./*" ++ suffix,
            "!././" ++ parent ++ "/pick*" ++ suffix,
            "!" ++ parent ++ "/../pick*" ++ suffix,
            "!" ++ parent ++ "\\pick*" ++ suffix,
            "-" ++ parent ++ "/pick*" ++ suffix,
        };
        for (malformed) |member| {
            const single = [_][]const u8{member};
            var entry: Fixture.Entry = .{ .source = source };
            switch (kind) {
                .skill => entry.skills = &single,
                .prompt => entry.prompts = &single,
                .palette => entry.themes = &single,
            }
            const value = try Fixture.settings(a, entry);
            try t.expectError(path_error, Fixture.combined(a, value, cwd, base, plan, kind == .palette));
            if (kind == .palette) try t.expectError(path_error, Fixture.colors(a, value, cwd, base, plan));
        }
        // Byte-exact matching on both platforms, and no implicit defaults.
        for ([_][]const u8{ "!" ++ upper_parent ++ "/pick*" ++ suffix, "!" ++ parent ++ "/PICK*" ++ suffix, "!" ++ parent ++ "/absent*" ++ suffix, "+" ++ parent ++ "/pick*" ++ suffix }) |member| {
            const single = [_][]const u8{member};
            var entry: Fixture.Entry = .{ .source = source };
            switch (kind) {
                .skill => entry.skills = &single,
                .prompt => entry.prompts = &single,
                .palette => entry.themes = &single,
            }
            const value = try Fixture.settings(a, entry);
            try t.expectError(invalid, Fixture.combined(a, value, cwd, base, plan, kind == .palette));
            if (kind == .palette) try t.expectError(invalid, Fixture.colors(a, value, cwd, base, plan));
        }

        var entry: Fixture.Entry = .{ .source = source };
        const pattern = "!" ++ parent ++ "/pick*" ++ suffix;
        switch (kind) {
            .skill => entry.skills = &.{pattern},
            .prompt => entry.prompts = &.{pattern},
            .palette => entry.themes = &.{pattern},
        }
        const value = try Fixture.settings(a, entry);
        for ([_]?[]const u8{ null, cwd, base ++ "-wrong" }) |scope| {
            try t.expectError(invalid, Fixture.combined(a, value, cwd, scope, plan, kind == .palette));
            if (kind == .palette) try t.expectError(invalid, Fixture.colors(a, value, cwd, scope, plan));
        }
        var untyped = plan;
        untyped.personal_filters = &.{};
        var withheld = plan;
        withheld.user = &.{};
        var disabled = personal;
        disabled.skills_enabled = false;
        disabled.prompts_enabled = false;
        var shadowed = withheld;
        shadowed.project = &.{disabled};
        var empty = plan;
        empty.personal_filters = &.{.{ .path = personal.path, .skill_members = &.{}, .prompt_members = &.{}, .members = &.{}, .exact_registry_path = true }};
        for ([_]struct { selected: RegisteredPlan, failure: anyerror }{
            .{ .selected = untyped, .failure = error.ProjectPackageDeltaRequiresTypedMembers },
            .{ .selected = withheld, .failure = error.UnboundPersonalPackageDelta },
            .{ .selected = shadowed, .failure = error.UnsupportedProjectPackageMemberField },
            .{ .selected = empty, .failure = invalid },
        }) |attempt| {
            try t.expectError(attempt.failure, Fixture.combined(a, value, cwd, base, attempt.selected, kind == .palette));
            if (kind == .palette) try t.expectError(attempt.failure, Fixture.colors(a, value, cwd, base, attempt.selected));
        }
    }

    // Cap the expanded literal denial list, not just the number of patterns.
    // The prior unmatched Markdown minus remains valid if capacity allows.
    var full_skills: [packages.max_skill_members][]const u8 = undefined;
    var full_prompts: [packages.max_prompt_members][]const u8 = undefined;
    var full_themes: [packages.max_palette_declarations][]const u8 = undefined;
    for (&full_skills, 0..) |*member, index| member.* = try std.fmt.allocPrint(a, "skills/bounded-{d}.md", .{index});
    for (&full_prompts, 0..) |*member, index| member.* = try std.fmt.allocPrint(a, "prompts/bounded-{d}.md", .{index});
    for (&full_themes, 0..) |*member, index| member.* = try std.fmt.allocPrint(a, "themes/bounded-{d}.json", .{index});
    var full = plan;
    full.personal_filters = &.{.{ .path = personal.path, .skill_members = &full_skills, .prompt_members = &full_prompts, .members = &full_themes, .exact_registry_path = true }};
    const whole = try Fixture.settings(a, .{ .source = source, .skills = &.{"!skills/bounded-*.md"}, .prompts = &.{"!prompts/bounded-*.md"}, .themes = &.{"!themes/bounded-*.json"} });
    const full_denied = (try Fixture.combined(a, whole, cwd, base, full, true)).personalDenials(personal.path);
    try Fixture.equalNames(&full_skills, full_denied.skills);
    try Fixture.equalNames(&full_prompts, full_denied.prompts);
    try t.expectEqual(@as(usize, 0), (try Fixture.colors(a, whole, cwd, base, full)).forPersonalPath(full, personal.path).?.len);
    try Fixture.equalNames(&full_themes, full.personalPaletteMembers(personal.path).?);
    for ([_]bool{ false, true }) |reverse| {
        const skill_rules: [2][]const u8 = if (reverse) .{ "-skills/unlisted.md", "!skills/bounded-*.md" } else .{ "!skills/bounded-*.md", "-skills/unlisted.md" };
        const prompt_rules: [2][]const u8 = if (reverse) .{ "-prompts/unlisted.md", "!prompts/bounded-*.md" } else .{ "!prompts/bounded-*.md", "-prompts/unlisted.md" };
        const skill_value = try Fixture.settings(a, .{ .source = source, .skills = &skill_rules });
        const prompt_value = try Fixture.settings(a, .{ .source = source, .prompts = &prompt_rules });
        try t.expectError(error.InvalidPackageSkillFilter, Fixture.combined(a, skill_value, cwd, base, full, false));
        try t.expectError(error.InvalidPackagePromptFilter, Fixture.combined(a, prompt_value, cwd, base, full, false));
        var spare = full;
        spare.personal_filters = &.{.{ .path = personal.path, .skill_members = full_skills[0 .. full_skills.len - 1], .prompt_members = full_prompts[0 .. full_prompts.len - 1], .members = &full_themes, .exact_registry_path = true }};
        const remaining = (try Fixture.combined(a, skill_value, cwd, base, spare, false)).personalDenials(personal.path).skills;
        try t.expectEqual(full_skills.len, remaining.len);
        try t.expectEqualStrings("skills/unlisted.md", remaining[if (reverse) 0 else remaining.len - 1]);
        const remaining_prompts = (try Fixture.combined(a, prompt_value, cwd, base, spare, false)).personalDenials(personal.path).prompts;
        try t.expectEqual(full_prompts.len, remaining_prompts.len);
        try t.expectEqualStrings("prompts/unlisted.md", remaining_prompts[if (reverse) 0 else remaining_prompts.len - 1]);
    }
}

test "held personal skill parent minus maps only its retained immediate marker" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sep = std.fs.path.sep_str;
    const cwd = fixture_base ++ sep ++ "work";
    const base = cwd ++ sep ++ ".pi";
    const personal: packages.Package = .{ .name = "marker-owner", .path = fixture_base ++ sep ++ "marker" };
    const source = try std.fmt.allocPrint(a, "path:{s}", .{personal.path});
    const marker = "skills/review/SKILL.md";
    const positives = [_][]const u8{ marker, "skills/review-extra/SKILL.md", "skills/review/examples/SKILL.md", "skills/review/ordinary.md" };
    const plan: RegisteredPlan = .{
        .user = &.{personal},
        .personal_filters = &.{.{ .path = personal.path, .skill_members = &positives, .prompt_members = &.{"prompts/keep.md"}, .members = &.{"themes/keep.json"}, .exact_registry_path = true }},
    };
    const Fixture = struct {
        const Entry = struct {
            source: []const u8,
            autoload: bool = false,
            skills: ?[]const []const u8 = null,
            prompts: ?[]const []const u8 = null,
            themes: ?[]const []const u8 = null,
        };

        fn settings(alloc: Allocator, entry: Entry) !std.json.Value {
            const raw = try std.json.Stringify.valueAlloc(alloc, .{ .packages = [_]Entry{entry} }, .{ .emit_null_optional_fields = false });
            return std.json.parseFromSliceLeaky(std.json.Value, alloc, raw, .{});
        }

        fn combined(alloc: Allocator, value: std.json.Value, work: []const u8, scope: ?[]const u8, selected: RegisteredPlan, palettes: bool) !ProjectPackagePolicies {
            return compileProjectPackagePolicyWithPlan(alloc, value, work, selected.project, selected.user, palettes, scope, selected);
        }
    };

    for ([_][]const u8{ source, personal.path }) |identity| {
        for ([_][]const u8{ "-skills/review", "-./skills/review" }) |parent| {
            const value = try Fixture.settings(a, .{ .source = identity, .skills = &.{parent} });
            const policy = try Fixture.combined(a, value, cwd, base, plan, false);
            try t.expectEqual(@as(usize, 0), policy.installed.len);
            try t.expectEqual(@as(usize, 1), policy.personal.len);
            try t.expectEqualStrings(personal.path, policy.personal[0].path);
            const denied = policy.personalDenials(personal.path);
            try t.expectEqual(@as(usize, 1), denied.skills.len);
            try t.expectEqualStrings(marker, denied.skills[0]);
            try t.expectEqual(@as(usize, 0), denied.prompts.len);
            try t.expectEqual(positives.len, plan.personalSkillMembers(personal.path).?.len);
            for (&positives, plan.personalSkillMembers(personal.path).?) |want, got| try t.expectEqualStrings(want, got);
        }
    }

    // Exact file denials retain precedence, even with a synthetic lexical
    // .md directory/file collision or a .md parent with no exact file row.
    for ([_][]const []const u8{ &.{ "skills/review.md", "skills/review.md/SKILL.md" }, &.{"skills/review.md/SKILL.md"} }) |members| {
        var collision = plan;
        collision.personal_filters = &.{.{ .path = personal.path, .skill_members = members, .members = null, .exact_registry_path = true }};
        const value = try Fixture.settings(a, .{ .source = source, .skills = &.{ "-./skills/review.md", "-skills/absent.md" } });
        const denied = (try Fixture.combined(a, value, cwd, base, collision, false)).personalDenials(personal.path).skills;
        try t.expectEqual(@as(usize, 2), denied.len);
        try t.expectEqualStrings("skills/review.md", denied[0]);
        try t.expectEqualStrings("skills/absent.md", denied[1]);
    }

    // Mapping a parent never bypasses the same normalized duplicate check.
    for ([_][]const u8{ "-./skills/review", "-" ++ marker, "!./" ++ marker, "!skills/review/*.md" }) |overlap| {
        for ([_]bool{ false, true }) |reverse| {
            const pair: [2][]const u8 = if (reverse) .{ overlap, "-skills/review" } else .{ "-skills/review", overlap };
            const value = try Fixture.settings(a, .{ .source = source, .skills = &pair });
            try t.expectError(error.DuplicatePackageSkillPath, Fixture.combined(a, value, cwd, base, plan, false));
        }
    }
    for ([_][]const u8{ "-skills/missing", "-skills/REVIEW", "-skills", "-review", "-../skills/review", "-././skills/review", "-skills/review/", "-skills/*/review", "-skills/review/**", "-skills\\review", "!skills/review" }) |parent| {
        const value = try Fixture.settings(a, .{ .source = source, .skills = &.{parent} });
        try t.expectError(error.InvalidPackageSkillPath, Fixture.combined(a, value, cwd, base, plan, false));
    }
    const positive = try Fixture.settings(a, .{ .source = source, .skills = &.{"+skills/review"} });
    try t.expectError(error.InvalidPackageSkillFilter, Fixture.combined(a, positive, cwd, base, plan, false));
    const parent_value = try Fixture.settings(a, .{ .source = source, .skills = &.{"-skills/review"} });
    for ([_]?[]const u8{ null, cwd, base ++ "-other" }) |scope| {
        try t.expectError(error.InvalidPackageSkillPath, Fixture.combined(a, parent_value, cwd, scope, plan, false));
    }
    const raw_parent = try Fixture.settings(a, .{ .source = personal.path, .skills = &.{"-skills/review"} });
    try t.expectError(error.UnsupportedProjectPackageMemberSource, Fixture.combined(a, raw_parent, cwd, null, plan, false));
    const relative = try Fixture.settings(a, .{ .source = "../marker", .skills = &.{"-skills/review"} });
    try t.expectError(error.UnboundPersonalPackageDelta, Fixture.combined(a, relative, cwd, base, plan, false));
    for ([_][]const u8{ "./marker", "../../marker" }) |invalid| {
        const value = try Fixture.settings(a, .{ .source = invalid, .skills = &.{"-skills/review"} });
        try t.expectError(error.UnsupportedProjectPackageMemberSource, Fixture.combined(a, value, cwd, base, plan, false));
    }

    // Descendants and ordinary files provide no immediate marker proof.
    var no_marker = plan;
    no_marker.personal_filters = &.{.{ .path = personal.path, .skill_members = positives[1..], .members = null, .exact_registry_path = true }};
    try t.expectError(error.InvalidPackageSkillPath, Fixture.combined(a, parent_value, cwd, base, no_marker, false));
    var bare = plan;
    bare.personal_filters = &.{.{ .path = personal.path, .skill_members = &.{"review/SKILL.md"}, .members = null, .exact_registry_path = true }};
    const bare_parent = try Fixture.settings(a, .{ .source = source, .skills = &.{"-review"} });
    try t.expectError(error.InvalidPackageSkillPath, Fixture.combined(a, bare_parent, cwd, base, bare, false));
    var ambiguous = plan;
    ambiguous.personal_filters = &.{.{ .path = personal.path, .skill_members = &.{ marker, marker }, .members = null, .exact_registry_path = true }};
    try t.expectError(error.InvalidPackageSkillFilter, Fixture.combined(a, parent_value, cwd, base, ambiguous, false));

    var untyped = plan;
    untyped.personal_filters = &.{};
    var withheld = plan;
    withheld.user = &.{};
    var disabled = personal;
    disabled.skills_enabled = false;
    disabled.prompts_enabled = false;
    var shadowed = withheld;
    shadowed.project = &.{disabled};
    var empty = plan;
    empty.personal_filters = &.{.{ .path = personal.path, .skill_members = &.{}, .members = null, .exact_registry_path = true }};
    for ([_]struct { selected: RegisteredPlan, failure: anyerror }{
        .{ .selected = untyped, .failure = error.ProjectPackageDeltaRequiresTypedMembers },
        .{ .selected = withheld, .failure = error.UnboundPersonalPackageDelta },
        .{ .selected = shadowed, .failure = error.UnsupportedProjectPackageMemberField },
        .{ .selected = empty, .failure = error.InvalidPackageSkillPath },
    }) |attempt| {
        try t.expectError(attempt.failure, Fixture.combined(a, parent_value, cwd, base, attempt.selected, false));
    }

    // No parent mapping for another category.
    const prompt_parent = try Fixture.settings(a, .{ .source = source, .prompts = &.{"-skills/review"} });
    try t.expectError(error.InvalidPackagePromptPath, Fixture.combined(a, prompt_parent, cwd, base, plan, false));
    const palette_parent = try Fixture.settings(a, .{ .source = source, .themes = &.{"-skills/review"} });
    try t.expectError(error.InvalidPackagePalettePath, Fixture.combined(a, palette_parent, cwd, base, plan, true));
    try t.expectError(error.InvalidPackagePalettePath, projectPaletteFilterProjection(a, palette_parent, cwd, base, plan.project, plan));
}

test "held personal parent delta selects only retained CWD identity in both projections" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sep = std.fs.path.sep_str;
    const cwd = fixture_base ++ sep ++ "work";
    const base = cwd ++ sep ++ ".pi";
    const target: packages.Package = .{ .name = "cwd-retained", .path = cwd ++ sep ++ "vendor" ++ sep ++ "pkg" };
    const counterpart: packages.Package = .{ .name = "settings-retained", .path = base ++ sep ++ "vendor" ++ sep ++ "pkg" };
    const single: packages.Package = .{ .name = "single-retained", .path = cwd ++ sep ++ "pkg" };
    const prefixed = try std.fmt.allocPrint(a, "path:{s}", .{target.path});
    const single_prefixed = try std.fmt.allocPrint(a, "path:{s}", .{single.path});
    const portable = "../vendor/pkg";
    const native = "..\\vendor\\pkg";
    const single_portable = "../pkg";
    const single_native = "..\\pkg";
    const skills = [_][]const u8{ "skills/keep.md", "skills/drop.md" };
    const prompts = [_][]const u8{ "prompts/keep.md", "prompts/drop.md" };
    const themes = [_][]const u8{ "themes/keep.json", "themes/drop.json" };
    const plan: RegisteredPlan = .{
        .user = &.{ target, counterpart, single },
        .personal_filters = &.{
            .{ .path = target.path, .skill_members = &skills, .prompt_members = &prompts, .members = &themes, .exact_registry_path = true },
            .{ .path = counterpart.path, .skill_members = &skills, .prompt_members = &prompts, .members = &themes, .exact_registry_path = true },
            .{ .path = single.path, .skill_members = &skills, .prompt_members = &prompts, .members = &themes, .exact_registry_path = true },
        },
    };
    const Fixture = struct {
        const Entry = struct {
            source: []const u8,
            autoload: bool = false,
            skills: []const []const u8 = &.{"-skills/drop.md"},
            prompts: []const []const u8 = &.{"-./prompts/drop.md"},
            themes: []const []const u8 = &.{"-themes/drop.json"},
        };

        fn settings(alloc: Allocator, entries: []const Entry) !std.json.Value {
            const raw = try std.json.Stringify.valueAlloc(alloc, .{ .packages = entries }, .{});
            return std.json.parseFromSliceLeaky(std.json.Value, alloc, raw, .{});
        }

        fn check(alloc: Allocator, value: std.json.Value, work: []const u8, scope: []const u8, selected: RegisteredPlan, expected: []const u8) !void {
            const policy = try compileProjectPackagePolicyWithPlan(alloc, value, work, selected.project, selected.user, true, scope, selected);
            try t.expectEqual(@as(usize, 0), policy.installed.len);
            try t.expectEqual(@as(usize, 1), policy.personal.len);
            try t.expectEqualStrings(expected, policy.personal[0].path);
            const denied = policy.personalDenials(expected);
            try t.expectEqual(@as(usize, 1), denied.skills.len);
            try t.expectEqual(@as(usize, 1), denied.prompts.len);
            try t.expectEqualStrings("skills/drop.md", denied.skills[0]);
            try t.expectEqualStrings("prompts/drop.md", denied.prompts[0]);
            const palette = try projectPaletteFilterProjection(alloc, value, work, scope, selected.project, selected);
            try t.expect(palette.forPath(expected) == null);
            try t.expectEqual(@as(usize, 1), palette.forPersonalPath(selected, expected).?.len);
            try t.expectEqualStrings("themes/keep.json", palette.forPersonalPath(selected, expected).?[0]);
            for (selected.user) |row| {
                if (std.mem.eql(u8, row.path, expected)) continue;
                try t.expectEqual(@as(usize, 0), policy.personalDenials(row.path).skills.len);
                try t.expectEqual(@as(usize, 0), policy.personalDenials(row.path).prompts.len);
                try t.expectEqual(@as(usize, 2), palette.forPersonalPath(selected, row.path).?.len);
            }
        }

        fn refuse(alloc: Allocator, value: std.json.Value, work: []const u8, scope: ?[]const u8, selected: RegisteredPlan, failure: anyerror) !void {
            try t.expectError(failure, compileProjectPackagePolicyWithPlan(alloc, value, work, selected.project, selected.user, true, scope, selected));
            try t.expectError(failure, projectPaletteFilterProjection(alloc, value, work, scope, selected.project, selected));
        }
    };

    const aliases: []const []const u8 = if (builtin.os.tag == .windows)
        &.{ portable, native, prefixed, target.path }
    else
        &.{ portable, prefixed, target.path };
    const single_aliases: []const []const u8 = if (builtin.os.tag == .windows)
        &.{ single_portable, single_native, single_prefixed, single.path }
    else
        &.{ single_portable, single_prefixed, single.path };
    for (aliases) |identity| {
        const value = try Fixture.settings(a, &.{.{ .source = identity }});
        try Fixture.check(a, value, cwd, base, plan, target.path);
        // A distinct project .pi registration is not the CWD identity.
        var project_counterpart = plan;
        project_counterpart.project = &.{counterpart};
        project_counterpart.user = &.{ target, single };
        try Fixture.check(a, value, cwd, base, project_counterpart, target.path);
    }
    for (single_aliases) |identity| {
        try Fixture.check(a, try Fixture.settings(a, &.{.{ .source = identity }}), cwd, base, plan, single.path);
    }
    if (builtin.os.tag != .windows) {
        for ([_][]const u8{ native, single_native }) |identity| {
            try Fixture.refuse(a, try Fixture.settings(a, &.{.{ .source = identity }}), cwd, base, plan, error.UnsupportedProjectPackageMemberSource);
        }
    }

    // All equivalent byte-exact CWD keys collide, in both declaration orders.
    for ([_][]const []const u8{ aliases, single_aliases }) |group| {
        for (group) |left| {
            for (group) |right| {
                const duplicate = try Fixture.settings(a, &.{ .{ .source = left }, .{ .source = right } });
                try Fixture.refuse(a, duplicate, cwd, base, plan, error.DuplicateProjectPackageMemberSource);
            }
        }
    }

    const parent = try Fixture.settings(a, &.{.{ .source = portable }});
    for ([_]?[]const u8{ null, cwd, base ++ "-other" }) |wrong| {
        try Fixture.refuse(a, parent, cwd, wrong, plan, error.UnsupportedProjectPackageMemberSource);
        const native_parent = try Fixture.settings(a, &.{.{ .source = native }});
        try Fixture.refuse(a, native_parent, cwd, wrong, plan, error.UnsupportedProjectPackageMemberSource);
    }
    // Unknown or withheld CWD identity cannot fall back to its explicit
    // .pi counterpart even if the latter is retained and fully typed.
    var withheld = plan;
    withheld.user = &.{counterpart};
    try Fixture.refuse(a, parent, cwd, base, withheld, error.UnboundPersonalPackageDelta);
    if (builtin.os.tag == .windows) {
        try Fixture.refuse(a, try Fixture.settings(a, &.{.{ .source = native }}), cwd, base, withheld, error.UnboundPersonalPackageDelta);
    }
    var untyped = plan;
    untyped.personal_filters = &.{};
    try Fixture.refuse(a, parent, cwd, base, untyped, error.ProjectPackageDeltaRequiresTypedMembers);
    var disabled = target;
    disabled.skills_enabled = false;
    disabled.prompts_enabled = false;
    var shadowed = plan;
    shadowed.project = &.{disabled};
    shadowed.user = &.{ counterpart, single };
    for (aliases) |identity| {
        try Fixture.refuse(a, try Fixture.settings(a, &.{.{ .source = identity }}), cwd, base, shadowed, error.UnsupportedProjectPackageMemberField);
    }
    var no_personal = plan;
    no_personal.user = &.{};
    try Fixture.refuse(a, parent, cwd, base, no_personal, error.UnboundPersonalPackageDelta);

    for ([_][]const u8{
        "../vendor/missing", "../vendor/Pkg", "../unknown",
    }) |unknown| {
        try Fixture.refuse(a, try Fixture.settings(a, &.{.{ .source = unknown }}), cwd, base, plan, error.UnboundPersonalPackageDelta);
    }
    if (builtin.os.tag == .windows) {
        for ([_][]const u8{ "..\\vendor\\missing", "..\\Vendor\\pkg" }) |unknown| {
            try Fixture.refuse(a, try Fixture.settings(a, &.{.{ .source = unknown }}), cwd, base, plan, error.UnboundPersonalPackageDelta);
        }
    }
    const part = "b" ** 96;
    for ([_][]const u8{
        "./vendor/pkg",        "vendor/pkg",                    "pkg",                         "vendor\\pkg",                                                  ".\\vendor\\pkg",
        "path:../vendor/pkg",  "../",                           "../../vendor/pkg",            ".././vendor/pkg",                                              "../vendor/../pkg",
        "../vendor//pkg",      "../vendor/pkg/",                "../vendor\\pkg",              "../vendor/NUL.md",                                             "../.hidden",
        "../vendor/*",         "../a/b/c/d/e/f/g/h/i",          "../vendor/" ++ ("a" ** 97),   "../" ++ part ++ "/" ++ part ++ "/" ++ part ++ "/" ++ part,     "..\\",
        "..\\..\\vendor\\pkg", "..\\vendor/pkg",                "..\\vendor\\..\\pkg",         "..\\vendor\\pkg\\",                                            "..\\vendor\\NUL.md",
        "..\\vendor\\*",       "..\\a\\b\\c\\d\\e\\f\\g\\h\\i", "..\\vendor\\" ++ ("a" ** 97), "..\\" ++ part ++ "\\" ++ part ++ "\\" ++ part ++ "\\" ++ part,
    }) |invalid| {
        try Fixture.refuse(a, try Fixture.settings(a, &.{.{ .source = invalid }}), cwd, base, plan, error.UnsupportedProjectPackageMemberSource);
    }

    // Positive/force additions remain outside the personal delta grammar.
    const additions = try Fixture.settings(a, &.{.{ .source = portable, .themes = &.{"+themes/drop.json"} }});
    try Fixture.refuse(a, additions, cwd, base, plan, error.InvalidPackagePaletteFilter);
    const wrong_mode = try Fixture.settings(a, &.{.{ .source = portable, .autoload = true }});
    try Fixture.refuse(a, wrong_mode, cwd, base, plan, error.UnsupportedProjectPackageAutoload);
}

test "held owner nested child keys intersect only the exact registered profile descendant" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sep = std.fs.path.sep_str;
    const portable = "packages/example";
    const native = "packages\\example";
    const target: packages.Package = .{ .name = "example", .path = fixture_base ++ sep ++ "packages" ++ sep ++ "example" };
    const sibling: packages.Package = .{ .name = "example", .path = (comptime std.fs.path.dirname(fixture_base).?) ++ sep ++ "packages" ++ sep ++ "example" };
    const case_other: packages.Package = .{ .name = "example", .path = fixture_base ++ sep ++ "packages" ++ sep ++ "Example" };
    const exact = try std.fmt.allocPrint(a, "path:{s}", .{target.path});
    const Fixture = struct {
        const Entry = struct {
            source: []const u8,
            skills: ?[]const []const u8 = &.{"skills/keep.md"},
            prompts: ?[]const []const u8 = &.{"prompts/keep.md"},
            themes: ?[]const []const u8 = null,
        };
        const Base = struct {
            path: ?[]const u8 = null,
            fn resolve(self: @This(), _: []u8) ![]const u8 {
                return self.path orelse error.FixtureHeldBaseDenied;
            }
        };
        fn raw(alloc: Allocator, entries: []const Entry) ![]const u8 {
            return std.json.Stringify.valueAlloc(alloc, .{ .packages = entries }, .{ .emit_null_optional_fields = false });
        }
        fn held(alloc: Allocator, raw_bytes: []const u8, base: Base, comptime markdown: bool) !Policy {
            const decoded = try decode(alloc, raw_bytes);
            defer decoded.deinit();
            return profilePolicyForCaptured(alloc, decoded.value, base, markdown);
        }
    };
    const held: Fixture.Base = .{ .path = fixture_base };
    const variants: []const []const u8 = if (builtin.os.tag == .windows) &.{ portable, native } else &.{portable};
    for (variants) |identity| {
        const valid = try Fixture.raw(a, &.{.{ .source = identity }});
        inline for (.{ true, false }) |markdown| {
            const policy = try Fixture.held(a, valid, held, markdown);
            defer policy.deinit(a);
            try t.expect(policy.only_with_members[0].exact_registry_path);
            const plan = try selectRegistered(a, &.{}, &.{ sibling, case_other, target }, policy);
            try t.expectEqual(@as(usize, 1), plan.user.len);
            try t.expectEqualStrings(target.path, plan.user[0].path);
            try t.expectEqualStrings("skills/keep.md", plan.personalSkillMembers(target.path).?[0]);
            try t.expectEqualStrings("prompts/keep.md", plan.personalPromptMembers(target.path).?[0]);
            try t.expect(plan.personalPaletteMembers(target.path) == null);
            const missing = try selectRegistered(a, &.{}, &.{ sibling, case_other }, policy);
            try t.expectEqual(@as(usize, 0), missing.user.len);
            const shadowed = try selectRegistered(a, &.{target}, &.{target}, policy);
            try t.expectEqual(@as(usize, 0), shadowed.user.len);
            try t.expectError(error.FixtureHeldBaseDenied, Fixture.held(a, valid, .{}, markdown));
            try t.expectError(error.UnsupportedPackageSelectionSource, parse(a, valid, fixture_base));
        }
        for ([_][]const u8{ identity, "./packages/example", exact, portable }) |equivalent| {
            for ([_]bool{ true, false }) |reverse| {
                const duplicate = try Fixture.raw(a, &.{ .{ .source = if (reverse) equivalent else identity }, .{ .source = if (reverse) identity else equivalent } });
                try t.expectError(error.DuplicateFilteredPackageSelection, Fixture.held(a, duplicate, held, true));
            }
        }
        for ([_]Fixture.Entry{ .{ .source = identity, .skills = null }, .{ .source = identity, .prompts = null } }) |incomplete|
            try t.expectError(error.UnsupportedPackageSelectionSource, Fixture.held(a, try Fixture.raw(a, &.{incomplete}), held, false));
        const plain = try std.json.Stringify.valueAlloc(a, .{ .packages = [_][]const u8{identity} }, .{});
        try t.expectError(error.UnsupportedPackageSelectionSource, Fixture.held(a, plain, held, true));
    }
    if (builtin.os.tag != .windows) try t.expectError(error.UnsupportedPackageSelectionSource, Fixture.held(a, try Fixture.raw(a, &.{.{ .source = native }}), held, true));
    for ([_][]const u8{
        "example",                  "packages/../example",      "packages/./example", "packages//example",     "packages/example/",         "packages/NUL.md",
        "packages\\nested/example", "packages/nested\\example", "/packages/example",  "C:\\packages\\example", "https://example.invalid/p", "git:example/repo",
        "npm:@example/p",           "@example/package",         "file:///example/p",  "a/b/c/d/e/f/g/h/i",
    }) |invalid| try t.expectError(error.UnsupportedPackageSelectionSource, Fixture.held(a, try Fixture.raw(a, &.{.{ .source = invalid }}), held, true));
}

test "held owner typed sibling identity requires explicit Markdown categories and exact registered row" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sep = std.fs.path.sep_str;
    const parent = comptime std.fs.path.dirname(fixture_base).?;
    const target: packages.Package = .{ .name = "registered-sibling", .path = parent ++ sep ++ "packages" ++ sep ++ "local-global-pkg" };
    const single: packages.Package = .{ .name = "registered-single", .path = parent ++ sep ++ "single" };
    const withheld: packages.Package = .{ .name = "withheld-sibling", .path = parent ++ sep ++ "packages" ++ sep ++ "other" };
    const inside: packages.Package = .{ .name = "inside", .path = fixture_base ++ sep ++ "inside" };
    const target_prefixed = try std.fmt.allocPrint(a, "path:{s}", .{target.path});
    const portable = "../packages/local-global-pkg";
    const native = "..\\packages\\local-global-pkg";
    const rows = [_]packages.Package{ target, single, withheld, inside };
    const Fixture = struct {
        const Base = struct {
            path: ?[]const u8,
            calls: *usize,

            fn resolve(self: @This(), _: []u8) ![]const u8 {
                self.calls.* += 1;
                return self.path orelse error.FixtureHeldBaseDenied;
            }
        };
        const Entry = struct {
            source: []const u8,
            skills: ?[]const []const u8 = &.{"skills/keep.md"},
            prompts: ?[]const []const u8 = &.{"prompts/keep.md"},
            themes: ?[]const []const u8 = &.{"themes/keep.json"},
        };

        fn raw(alloc: Allocator, entries: []const Entry) ![]const u8 {
            return std.json.Stringify.valueAlloc(alloc, .{ .packages = entries }, .{ .emit_null_optional_fields = false });
        }

        fn held(alloc: Allocator, bytes: []const u8, base: Base, comptime markdown: bool) !Policy {
            const decoded = try decode(alloc, bytes);
            defer decoded.deinit();
            return profilePolicyForCaptured(alloc, decoded.value, base, markdown);
        }

        fn selected(alloc: Allocator, policy: Policy, registered: []const packages.Package, expected: []const u8) !void {
            try t.expect(policy == .only_with_members);
            try t.expectEqual(@as(usize, 1), policy.only_with_members.len);
            try t.expect(policy.only_with_members[0].exact_registry_path);
            const plan = try selectRegistered(alloc, &.{}, registered, policy);
            try t.expectEqual(@as(usize, 1), plan.user.len);
            try t.expectEqualStrings(expected, plan.user[0].path);
            try t.expectEqual(@as(usize, 1), plan.personalSkillMembers(expected).?.len);
            try t.expectEqual(@as(usize, 1), plan.personalPromptMembers(expected).?.len);
            try t.expectEqual(@as(usize, 1), plan.personalPaletteMembers(expected).?.len);
            try t.expectEqualStrings("skills/keep.md", plan.personalSkillMembers(expected).?[0]);
            try t.expectEqualStrings("prompts/keep.md", plan.personalPromptMembers(expected).?[0]);
            try t.expectEqualStrings("themes/keep.json", plan.personalPaletteMembers(expected).?[0]);
        }
    };
    var calls: usize = 0;
    const held: Fixture.Base = .{ .path = fixture_base, .calls = &calls };
    const aliases: []const []const u8 = if (builtin.os.tag == .windows) &.{ portable, native } else &.{portable};
    inline for (.{ false, true }) |markdown| {
        for (aliases) |identity| {
            const raw = try Fixture.raw(a, &.{.{ .source = identity }});
            const before = calls;
            const policy = try Fixture.held(a, raw, held, markdown);
            defer policy.deinit(a);
            try t.expectEqual(before + 1, calls);
            try Fixture.selected(a, policy, &rows, target.path);
            // The unheld pure parser never receives this new spelling.
            try t.expectError(error.UnsupportedPackageSelectionSource, parse(a, raw, fixture_base));

            // Omitted themes are not a new explicit allowlist. Both
            // Markdown categories remain typed and suppress conventional
            // palette fallback even if both lists are explicitly empty.
            for ([_]bool{ false, true }) |empty_markdown| {
                const skill_list: []const []const u8 = if (empty_markdown) &.{} else &.{"skills/keep.md"};
                const prompt_list: []const []const u8 = if (empty_markdown) &.{} else &.{"prompts/keep.md"};
                const omitted_raw = try Fixture.raw(a, &.{.{ .source = identity, .skills = skill_list, .prompts = prompt_list, .themes = null }});
                const omitted = try Fixture.held(a, omitted_raw, held, markdown);
                defer omitted.deinit(a);
                try t.expect(omitted == .only_with_members);
                try t.expectEqual(@as(usize, 1), omitted.only_with_members.len);
                try t.expect(omitted.only_with_members[0].exact_registry_path);
                const plan = try selectRegistered(a, &.{}, &rows, omitted);
                try t.expectEqual(@as(usize, 1), plan.user.len);
                try t.expectEqualStrings(target.path, plan.user[0].path);
                try t.expectEqual(skill_list.len, plan.personalSkillMembers(target.path).?.len);
                try t.expectEqual(prompt_list.len, plan.personalPromptMembers(target.path).?.len);
                try t.expect(plan.personalHasTypedMembers(target.path));
                try t.expect(plan.personalPaletteMembers(target.path) == null);
                try t.expectError(error.UnsupportedPackageSelectionSource, parse(a, omitted_raw, fixture_base));

                // A project palette delta cannot treat the manifest-default
                // category as an explicit inherited palette selection.
                const work = fixture_base ++ sep ++ "work";
                const scope = work ++ sep ++ ".pi";
                const delta_json = try std.json.Stringify.valueAlloc(a, .{ .packages = .{.{ .source = target_prefixed, .autoload = false, .themes = [_][]const u8{"-themes/keep.json"} }} }, .{});
                const delta = try std.json.parseFromSliceLeaky(std.json.Value, a, delta_json, .{});
                try t.expectError(error.ProjectPackageDeltaRequiresTypedMembers, compileProjectPackagePolicyWithPlan(a, delta, work, plan.project, plan.user, true, scope, plan));
                try t.expectError(error.ProjectPackageDeltaRequiresTypedMembers, projectPaletteFilterProjection(a, delta, work, scope, plan.project, plan));
            }
        }
        const one = try Fixture.raw(a, &.{.{ .source = "../single" }});
        const one_policy = try Fixture.held(a, one, held, markdown);
        defer one_policy.deinit(a);
        try Fixture.selected(a, one_policy, &rows, single.path);
        if (builtin.os.tag == .windows) {
            const native_one = try Fixture.raw(a, &.{.{ .source = "..\\single" }});
            const native_policy = try Fixture.held(a, native_one, held, markdown);
            defer native_policy.deinit(a);
            try Fixture.selected(a, native_policy, &rows, single.path);
        } else {
            try t.expectError(error.UnsupportedPackageSelectionSource, Fixture.held(a, try Fixture.raw(a, &.{.{ .source = native }}), held, markdown));
        }
    }

    // Empty arrays still type the owner policy and cannot trigger any
    // omitted-category default. Unknown sibling keys select no registration.
    const empty_raw = try Fixture.raw(a, &.{.{ .source = portable, .skills = &.{}, .prompts = &.{}, .themes = &.{} }});
    const empty = try Fixture.held(a, empty_raw, held, true);
    defer empty.deinit(a);
    const empty_plan = try selectRegistered(a, &.{}, &rows, empty);
    try t.expectEqual(@as(usize, 1), empty_plan.user.len);
    try t.expectEqualStrings(target.path, empty_plan.user[0].path);
    try t.expect(empty_plan.personalHasTypedMembers(target.path));
    try t.expectEqual(@as(usize, 0), empty_plan.personalSkillMembers(target.path).?.len);
    try t.expectEqual(@as(usize, 0), empty_plan.personalPromptMembers(target.path).?.len);
    try t.expectEqual(@as(usize, 0), empty_plan.personalPaletteMembers(target.path).?.len);
    for ([_][]const u8{ "../packages/unregistered", "../Packages/local-global-pkg", "../packages/LOCAL-GLOBAL-PKG" }) |identity| {
        const unknown = try Fixture.held(a, try Fixture.raw(a, &.{.{ .source = identity }}), held, false);
        defer unknown.deinit(a);
        const absent = try selectRegistered(a, &.{}, &rows, unknown);
        try t.expectEqual(@as(usize, 0), absent.user.len);
    }
    // Omitted-theme policy remains an exact registered intersection.
    const omitted_raw = try Fixture.raw(a, &.{.{ .source = portable, .themes = null }});
    const omitted = try Fixture.held(a, omitted_raw, held, false);
    defer omitted.deinit(a);
    const omitted_unknown = try selectRegistered(a, &.{}, &.{ withheld, inside }, omitted);
    try t.expectEqual(@as(usize, 0), omitted_unknown.user.len);
    const omitted_duplicate = try Fixture.raw(a, &.{ .{ .source = portable, .themes = null }, .{ .source = target_prefixed } });
    try t.expectError(error.DuplicateFilteredPackageSelection, Fixture.held(a, omitted_duplicate, held, true));
    const omitted_reverse = try Fixture.raw(a, &.{ .{ .source = target_prefixed }, .{ .source = portable, .themes = null } });
    try t.expectError(error.DuplicateFilteredPackageSelection, Fixture.held(a, omitted_reverse, held, true));

    // An exact disabled project row still shadows the whole personal row.
    var disabled = target;
    disabled.skills_enabled = false;
    disabled.prompts_enabled = false;
    const normal_raw = try Fixture.raw(a, &.{.{ .source = portable }});
    const normal = try Fixture.held(a, normal_raw, held, true);
    defer normal.deinit(a);
    const shadowed = try selectRegistered(a, &.{disabled}, &rows, normal);
    try t.expectEqual(@as(usize, 1), shadowed.project.len);
    try t.expectEqual(@as(usize, 0), shadowed.user.len);
    const omitted_shadow = try selectRegistered(a, &.{disabled}, &rows, omitted);
    try t.expectEqual(@as(usize, 1), omitted_shadow.project.len);
    try t.expectEqual(@as(usize, 0), omitted_shadow.user.len);
    const unregistered = try selectRegistered(a, &.{}, &.{ withheld, inside }, normal);
    try t.expectEqual(@as(usize, 0), unregistered.user.len);
    if (builtin.os.tag == .windows) {
        const alternate: packages.Package = .{ .name = "alternate", .path = parent ++ "/packages/local-global-pkg" };
        const exact = try selectRegistered(a, &.{}, &.{ target, alternate }, normal);
        try t.expectEqual(@as(usize, 1), exact.user.len);
        try t.expectEqualStrings(target.path, exact.user[0].path);
        const alternate_only = try selectRegistered(a, &.{}, &.{alternate}, normal);
        try t.expectEqual(@as(usize, 0), alternate_only.user.len);
    }

    const equivalent: []const []const u8 = if (builtin.os.tag == .windows) &.{ portable, native, target_prefixed } else &.{ portable, target_prefixed };
    for (equivalent) |left| {
        for (equivalent) |right| {
            const duplicate = try Fixture.raw(a, &.{ .{ .source = left }, .{ .source = right } });
            try t.expectError(error.DuplicateFilteredPackageSelection, Fixture.held(a, duplicate, held, true));
        }
    }
    // Existing exact path: and ./ typed policies do not need all three
    // lists. Their compatibility and unheld entry points remain unchanged.
    const previous_exact = try Fixture.raw(a, &.{.{ .source = target_prefixed, .skills = null, .themes = null }});
    const old_exact = try parse(a, previous_exact, fixture_base);
    defer old_exact.deinit(a);
    const old_plan = try selectRegistered(a, &.{}, &rows, old_exact);
    try t.expectEqual(@as(usize, 1), old_plan.user.len);
    try t.expectEqualStrings(target.path, old_plan.user[0].path);
    try t.expect(old_plan.personalSkillMembers(target.path) == null);
    const previous_relative = try Fixture.raw(a, &.{.{ .source = "./inside", .prompts = null, .themes = null }});
    const old_relative = try parse(a, previous_relative, fixture_base);
    defer old_relative.deinit(a);
    const old_relative_plan = try selectRegistered(a, &.{}, &rows, old_relative);
    try t.expectEqual(@as(usize, 1), old_relative_plan.user.len);
    try t.expectEqualStrings(inside.path, old_relative_plan.user[0].path);

    for ([_]Fixture.Entry{
        .{ .source = portable, .skills = null },
        .{ .source = portable, .prompts = null },
        .{ .source = portable, .skills = null, .themes = null },
        .{ .source = portable, .prompts = null, .themes = null },
        .{ .source = portable, .skills = null, .prompts = null, .themes = null },
    }) |incomplete| {
        try t.expectError(error.UnsupportedPackageSelectionSource, Fixture.held(a, try Fixture.raw(a, &.{incomplete}), held, true));
    }
    for ([_][]const u8{
        "{\"packages\":[\"../packages/local-global-pkg\"]}",
        "{\"packages\":[{\"source\":\"./inside\",\"skills\":[]},\"../packages/local-global-pkg\"]}",
    }) |raw| try t.expectError(error.UnsupportedPackageSelectionSource, Fixture.held(a, raw, held, true));
    try t.expectError(error.InvalidPackagePaletteFilter, Fixture.held(a, "{\"packages\":[{\"source\":\"../packages/local-global-pkg\",\"skills\":[],\"prompts\":[],\"themes\":null}]}", held, false));
    try t.expectError(error.InvalidPackagePromptFilter, Fixture.held(a, "{\"packages\":[{\"source\":\"../packages/local-global-pkg\",\"skills\":[],\"prompts\":false,\"themes\":[]}]}", held, true));
    try t.expectError(error.InvalidPackageSkillFilter, Fixture.held(a, "{\"packages\":[{\"source\":\"../packages/local-global-pkg\",\"skills\":null,\"prompts\":[],\"themes\":[]}]}", held, true));

    const part = "b" ** 96;
    for ([_][]const u8{
        "packages/./local-global-pkg",       "local-global-pkg",              "packages\\./local-global-pkg",    target.path,
        "path:../packages/local-global-pkg", "../",                           "../../packages/local-global-pkg", ".././packages/local-global-pkg",
        "../packages/../local-global-pkg",   "../packages//local-global-pkg", "../packages/local-global-pkg/",   "../packages\\local-global-pkg",
        "../agent/inside",                   "../agent",                      "../packages/NUL.md",              "../.hidden",
        "../packages/*",                     "../a/b/c/d/e/f/g/h/i",          "../packages/" ++ ("a" ** 97),     "../" ++ part ++ "/" ++ part ++ "/" ++ part ++ "/" ++ part,
        "..\\",                              "..\\..\\pkg",                   "..\\packages/local-global-pkg",   "..\\packages\\..\\pkg",
        "..\\packages\\pkg\\",               "..\\agent\\inside",             "..\\agent",                       "..\\packages\\NUL.md",
        "..\\packages\\*",                   "..\\a\\b\\c\\d\\e\\f\\g\\h\\i",
    }) |invalid| {
        try t.expectError(error.UnsupportedPackageSelectionSource, Fixture.held(a, try Fixture.raw(a, &.{.{ .source = invalid }}), held, true));
    }
    // Refuse potential profile reentry via either parent syntax on
    // Windows, without denying an existing exact path: registration or
    // changing byte-exact Linux matching for a truly distinct sibling.
    const distinct: packages.Package = .{ .name = "case-distinct", .path = parent ++ sep ++ "AGENT" ++ sep ++ "inside" };
    const distinct_exact = try std.fmt.allocPrint(a, "path:{s}", .{distinct.path});
    const distinct_raw = try Fixture.raw(a, &.{.{ .source = "../AGENT/inside" }});
    const native_distinct = try Fixture.raw(a, &.{.{ .source = "..\\AGENT\\inside" }});
    if (builtin.os.tag == .windows) {
        try t.expectError(error.UnsupportedPackageSelectionSource, Fixture.held(a, distinct_raw, held, true));
        try t.expectError(error.UnsupportedPackageSelectionSource, Fixture.held(a, native_distinct, held, false));
        try t.expectError(error.UnsupportedPackageSelectionSource, Fixture.held(a, distinct_raw, held, false));
        try t.expectError(error.UnsupportedPackageSelectionSource, Fixture.held(a, native_distinct, held, true));
    } else {
        const distinct_policy = try Fixture.held(a, distinct_raw, held, true);
        defer distinct_policy.deinit(a);
        try Fixture.selected(a, distinct_policy, &.{ distinct, inside }, distinct.path);
        try t.expectError(error.UnsupportedPackageSelectionSource, Fixture.held(a, native_distinct, held, true));
    }
    // A genuinely case-sensitive Windows sibling with this folded name
    // has the pre-existing exact owner-key lane, not a folded identity.
    const explicit_distinct = try parse(a, try Fixture.raw(a, &.{.{ .source = distinct_exact }}), fixture_base);
    defer explicit_distinct.deinit(a);
    try Fixture.selected(a, explicit_distinct, &.{ distinct, inside }, distinct.path);
    const captured_distinct = try Fixture.held(a, try Fixture.raw(a, &.{.{ .source = distinct_exact }}), held, false);
    defer captured_distinct.deinit(a);
    try Fixture.selected(a, captured_distinct, &.{ distinct, inside }, distinct.path);

    const unrelated: packages.Package = .{ .name = "unrelated-profile-prefix", .path = parent ++ sep ++ "AGENT-peer" ++ sep ++ "package" };
    const unrelated_raw = try Fixture.raw(a, &.{.{ .source = "../AGENT-peer/package" }});
    const unrelated_policy = try Fixture.held(a, unrelated_raw, held, true);
    defer unrelated_policy.deinit(a);
    try Fixture.selected(a, unrelated_policy, &.{ unrelated, distinct, inside }, unrelated.path);
    if (builtin.os.tag == .windows) {
        const unrelated_native = try Fixture.held(a, try Fixture.raw(a, &.{.{ .source = "..\\AGENT-peer\\package" }}), held, false);
        defer unrelated_native.deinit(a);
        try Fixture.selected(a, unrelated_native, &.{ unrelated, distinct, inside }, unrelated.path);
    }

    const root_profile = if (builtin.os.tag == .windows) "C:\\agent" else "/agent";
    const root_held: Fixture.Base = .{ .path = root_profile, .calls = &calls };
    try t.expectError(error.UnsupportedPackageSelectionSource, Fixture.held(a, normal_raw, root_held, true));
    const refused_base: Fixture.Base = .{ .path = null, .calls = &calls };
    const before = calls;
    try t.expectError(error.FixtureHeldBaseDenied, Fixture.held(a, normal_raw, refused_base, true));
    try t.expectEqual(before + 1, calls);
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
