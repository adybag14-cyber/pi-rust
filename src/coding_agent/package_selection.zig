//! A profile package selection only intersects a previously approved local
//! registry. A settings path is never opened, installed or executed here.
const std = @import("std");
const builtin = @import("builtin");
const grammar = @import("configured_files.zig");
const packages = @import("packages.zig");
const Allocator = std.mem.Allocator;

pub const max_sources = 32;
pub const max_settings_bytes = 1024 * 1024;

pub const Policy = union(enum) {
    unchanged,
    only: []const []const u8,

    pub fn deinit(self: Policy, a: Allocator) void {
        switch (self) {
            .unchanged => {},
            .only => |paths| {
                for (paths) |path| a.free(path);
                a.free(paths);
            },
        }
    }

    pub fn allowsRegistered(self: Policy, canonical_registry_path: []const u8) bool {
        const selection = switch (self) {
            .unchanged => return true,
            .only => |paths| paths,
        };
        for (selection) |path| if (sameIdentity(path, canonical_registry_path)) return true;
        return false;
    }
};

/// An arena-owned plan over registered rows only, in existing scope order.
pub const RegisteredPlan = struct {
    project: []const packages.Package = &.{},
    user: []const packages.Package = &.{},
};

/// The optional project path is supplied only after project trust. Neither
/// registry selector nor this planner acquires a package-root capability.
pub fn loadRegistered(a: Allocator, io: std.Io, profile: ?[]const u8, trusted_project: ?[]const u8) !RegisteredPlan {
    const project: []const packages.Package = if (trusted_project) |dir| try packages.list(a, io, dir) else &.{};
    const user: []const packages.Package = if (profile) |dir| try packages.list(a, io, dir) else &.{};
    const policy: Policy = if (user.len == 0) .unchanged else try loadProfile(a, io, profile.?);
    defer policy.deinit(a);
    return selectRegistered(a, project, user, policy);
}

fn selectRegistered(a: Allocator, project: []const packages.Package, user: []const packages.Package, policy: Policy) !RegisteredPlan {
    var retained: std.ArrayList(packages.Package) = .empty;
    errdefer retained.deinit(a);
    personal: for (user) |candidate| {
        if (!policy.allowsRegistered(candidate.path)) continue;
        for (project) |winner| {
            // install persists the resolved local spelling; match it just as
            // the registry does. No display-name, case or filesystem guesses.
            if (std.mem.eql(u8, winner.path, candidate.path)) continue :personal;
        }
        try retained.append(a, candidate);
    }
    // Retain even a project row with both categories disabled: it still
    // shadows the entire personal row before any manifest can be read.
    return .{ .project = project, .user = try retained.toOwnedSlice(a) };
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
    const declared = (try sourceList(decoded.value)) orelse return .unchanged;
    if (declared.len == 0) return .{ .only = &.{} };
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try dir.realPath(io, &buffer);
    return parseList(a, declared, buffer[0..length]);
}

fn parseList(a: Allocator, declared: []const std.json.Value, canonical_profile_path: []const u8) !Policy {
    if (declared.len != 0 and !std.fs.path.isAbsolute(canonical_profile_path)) return error.InvalidPackageSelectionBase;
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
        "{\"source\":\"./alpha\"}",
    }) |unsupported| {
        const bytes = try std.fmt.allocPrint(t.allocator, "{{\"packages\":[\"./alpha\",{s}]}}", .{unsupported});
        defer t.allocator.free(bytes);
        try t.expectError(error.UnsupportedPackageSelectionSource, parse(t.allocator, bytes, fixture_base));
    }
}
