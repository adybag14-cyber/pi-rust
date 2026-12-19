//! AGENTS.md / CLAUDE.md walk + SYSTEM.md / APPEND_SYSTEM.md + global ~/.pi/agent
const std = @import("std");
const Io = std.Io;

pub const ContextKind = enum { agents, claude, system, append_system, other };

pub const ContextFile = struct {
    path: []const u8,
    content: []const u8,
    kind: ContextKind = .other,

    pub fn deinit(self: *ContextFile, gpa: std.mem.Allocator) void {
        gpa.free(self.path);
        gpa.free(self.content);
        self.* = undefined;
    }
};

pub const ContextBundle = struct {
    files: []ContextFile,
    /// If SYSTEM.md found, replaces default system prompt body.
    system_override: ?[]const u8 = null,
    /// APPEND_SYSTEM.md contents joined.
    append_system: []const u8 = "",

    pub fn deinit(self: *ContextBundle, gpa: std.mem.Allocator) void {
        for (self.files) |*f| f.deinit(gpa);
        gpa.free(self.files);
        if (self.system_override) |s| gpa.free(s);
        if (self.append_system.len > 0) gpa.free(self.append_system);
        self.* = undefined;
    }
};

/// User context first; explicit project trust enables root-to-cwd context.
pub fn discover(
    gpa: std.mem.Allocator,
    io: Io,
    cwd: []const u8,
    global_dir: ?[]const u8,
) !ContextBundle {
    return discoverTrusted(gpa, io, cwd, global_dir, true);
}

pub fn discoverTrusted(
    gpa: std.mem.Allocator,
    io: Io,
    cwd: []const u8,
    global_dir: ?[]const u8,
    trust_project: bool,
) !ContextBundle {
    return discoverOptions(gpa, io, cwd, global_dir, trust_project, true);
}

pub fn discoverOptions(gpa: std.mem.Allocator, io: Io, cwd: []const u8, global_dir: ?[]const u8, trusted: bool, include_files: bool) !ContextBundle {
    return discoverSnapshotInputs(gpa, io, cwd, global_dir, trusted, include_files, true, true);
}

/// Keep conventional SYSTEM and APPEND_SYSTEM discovery independently gated.
pub fn discoverSnapshotInputs(
    gpa: std.mem.Allocator,
    io: Io,
    cwd: []const u8,
    global_dir: ?[]const u8,
    trusted: bool,
    include_files: bool,
    include_system: bool,
    include_append_system: bool,
) !ContextBundle {
    var files: std.ArrayList(ContextFile) = .empty;
    errdefer {
        for (files.items) |*f| f.deinit(gpa);
        files.deinit(gpa);
    }

    var system_override: ?[]u8 = null;
    errdefer if (system_override) |s| gpa.free(s);
    var append_parts: std.ArrayList([]const u8) = .empty;
    const discovered_appends: ?*std.ArrayList([]const u8) = if (include_append_system) &append_parts else null;
    defer {
        for (append_parts.items) |p| gpa.free(p);
        append_parts.deinit(gpa);
    }

    if (global_dir) |gdir| {
        if (include_files) try tryContext(gpa, io, gdir, &files);
        if (include_system and !trusted) system_override = try loadOptional(gpa, io, gdir, "SYSTEM.md");
        try appendSystemFile(gpa, io, gdir, discovered_appends);
    }
    if (trusted) {
        if (include_files) {
            var ancestors: [128][]const u8 = undefined;
            var count: usize = 0;
            var current = cwd;
            while (count < ancestors.len) {
                ancestors[count] = current;
                count += 1;
                const parent = std.fs.path.dirname(current) orelse break;
                if (parent.len == 0 or parent.len >= current.len) break;
                current = parent;
            }
            while (count > 0) {
                count -= 1;
                const path = ancestors[count];
                if (global_dir) |profile| {
                    if (isConsumedProfileDirectory(path, profile)) continue;
                }
                try tryContext(gpa, io, path, &files);
            }
        }
        // The profile's identical conventional append was already collected.
        if (global_dir == null or !isConsumedProfileDirectory(cwd, global_dir.?))
            try appendSystemFile(gpa, io, cwd, discovered_appends);
        const local = try std.fs.path.join(gpa, &.{ cwd, ".pi" });
        defer gpa.free(local);
        if (include_system) {
            // The first admitted conventional SYSTEM.md wins. Only optional
            // absence permits fallback; a selected file's error propagates.
            system_override = try loadOptional(gpa, io, local, "SYSTEM.md");
            if (system_override == null) system_override = try loadOptional(gpa, io, cwd, "SYSTEM.md");
            if (system_override == null) {
                if (global_dir) |gdir| {
                    // Both trusted candidates were already tried. An
                    // equivalent profile spelling cannot add a fallback.
                    if (!isConsumedProfileDirectory(local, gdir) and !isConsumedProfileDirectory(cwd, gdir))
                        system_override = try loadOptional(gpa, io, gdir, "SYSTEM.md");
                }
            }
        }
        if (global_dir == null or !isConsumedProfileDirectory(local, global_dir.?))
            try appendSystemFile(gpa, io, local, discovered_appends);
    }
    const joined = try std.mem.join(gpa, "\n\n", append_parts.items);
    errdefer gpa.free(joined);
    return .{ .files = try files.toOwnedSlice(gpa), .system_override = system_override, .append_system = joined };
}

// A profile declared with one trailing native separator names the same
// already consumed ordinary ancestor. Do not resolve or otherwise alias it.
fn isConsumedProfileDirectory(ancestor: []const u8, profile: []const u8) bool {
    if (std.mem.eql(u8, ancestor, profile)) return true;
    const sep = std.fs.path.sep_str[0];
    if (profile.len == 0 or profile[profile.len - 1] != sep or
        !std.mem.eql(u8, ancestor, profile[0 .. profile.len - 1])) return false;

    const windows = @import("builtin").os.tag == .windows;
    const prefix: usize = if (windows) 3 else 1;
    if (ancestor.len <= prefix or !std.fs.path.isAbsolute(ancestor)) return false;
    if (windows and (!std.ascii.isAlphabetic(ancestor[0]) or ancestor[1] != ':' or ancestor[2] != sep))
        return false;

    var parts = std.mem.splitScalar(u8, ancestor[prefix..], sep);
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
        if (windows and (std.mem.indexOfAny(u8, part, "/:") != null or
            part[part.len - 1] == '.' or part[part.len - 1] == ' ')) return false;
    }
    return true;
}

fn tryContext(gpa: std.mem.Allocator, io: Io, dir: []const u8, out: *std.ArrayList(ContextFile)) !void {
    for ([_][]const u8{ "AGENTS.override.md", "AGENTS.md", "AGENTS.MD" }) |name| {
        if (try tryLoad(gpa, io, dir, name, .agents, out)) return;
    }
    for ([_][]const u8{ "CLAUDE.md", "CLAUDE.MD" }) |name| {
        if (try tryLoad(gpa, io, dir, name, .claude, out)) return;
    }
}

fn appendSystemFile(gpa: std.mem.Allocator, io: Io, dir: []const u8, parts: ?*std.ArrayList([]const u8)) !void {
    if (parts) |appends| {
        if (try loadOptional(gpa, io, dir, "APPEND_SYSTEM.md")) |value| {
            errdefer gpa.free(value);
            try appends.append(gpa, value);
        }
    }
}

fn tryLoad(
    gpa: std.mem.Allocator,
    io: Io,
    dir: []const u8,
    name: []const u8,
    kind: ContextKind,
    out: *std.ArrayList(ContextFile),
) !bool {
    const path = try std.fs.path.join(gpa, &.{ dir, name });
    defer gpa.free(path);
    const data = try readContext(gpa, io, path, false) orelse return false;
    errdefer gpa.free(data);
    const owned = try gpa.dupe(u8, path);
    errdefer gpa.free(owned);
    try out.append(gpa, .{
        .path = owned,
        .content = data,
        .kind = kind,
    });
    return true;
}

fn loadOptional(gpa: std.mem.Allocator, io: Io, dir: []const u8, name: []const u8) !?[]u8 {
    const path = try std.fs.path.join(gpa, &.{ dir, name });
    defer gpa.free(path);
    return readContext(gpa, io, path, false);
}

fn readContext(gpa: std.mem.Allocator, io: Io, path: []const u8, required: bool) !?[]u8 {
    const dir = Io.Dir.cwd();
    const stat = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => if (required) return err else return null,
        else => return err,
    };
    if (stat.kind != .file) {
        if (required) return error.ExpectedPromptFile;
        return null;
    }
    const data = try dir.readFileAlloc(io, path, gpa, .limited(1024 * 1024));
    errdefer gpa.free(data);
    if (!std.unicode.utf8ValidateSlice(data) or std.mem.indexOfScalar(u8, data, 0) != null) return error.InvalidContextEncoding;
    if (std.mem.startsWith(u8, data, "\xef\xbb\xbf")) {
        const stripped = try gpa.dupe(u8, data[3..]);
        gpa.free(data);
        return stripped;
    }
    return data;
}

/// Explicit @path file syntax prevents literal instructions from silently
/// uploading a same-named file in an untrusted working directory.
pub fn promptInput(arena: std.mem.Allocator, io: Io, cwd: []const u8, input: []const u8) ![]const u8 {
    if (input.len == 0 or input[0] != '@') return input;
    if (input.len == 1) return error.ExpectedPromptFile;
    if (input[1] == '@') return input[1..];
    const path = try std.fs.path.resolve(arena, &.{ cwd, input[1..] });
    return (try readContext(arena, io, path, true)).?;
}

pub fn assembleContextPrompt(gpa: std.mem.Allocator, files: []const ContextFile) ![]u8 {
    if (files.len == 0) return try gpa.dupe(u8, "");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "# Project context files\n\n");
    for (files) |f| {
        try out.appendSlice(gpa, "## ");
        try out.appendSlice(gpa, f.path);
        try out.appendSlice(gpa, "\n\n");
        try out.appendSlice(gpa, f.content);
        try out.appendSlice(gpa, "\n\n");
    }
    return try out.toOwnedSlice(gpa);
}

test "discover AGENTS and SYSTEM" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..n];

    const agents = try std.fs.path.join(gpa, &.{ root, "AGENTS.md" });
    defer gpa.free(agents);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = agents, .data = "root agents" });

    const system = try std.fs.path.join(gpa, &.{ root, "SYSTEM.md" });
    defer gpa.free(system);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = system, .data = "custom system" });

    const append = try std.fs.path.join(gpa, &.{ root, "APPEND_SYSTEM.md" });
    defer gpa.free(append);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = append, .data = "append me" });

    var bundle = try discover(gpa, io, root, null);
    defer bundle.deinit(gpa);

    try std.testing.expect(bundle.files.len >= 1);
    try std.testing.expect(bundle.system_override != null);
    try std.testing.expectEqualStrings("custom system", bundle.system_override.?);
    try std.testing.expect(std.mem.indexOf(u8, bundle.append_system, "append me") != null);
}

test "context disable skips profile and trusted ancestors but keeps system inputs" {
    const t = std.testing;
    const gpa = t.allocator;
    const owned_io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var root_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(owned_io, &root_buf)];
    const profile = try std.fs.path.join(a, &.{ root, "profile" });
    const cwd = try std.fs.path.join(a, &.{ root, "outer", "project" });

    // A trusted walk can reach the filesystem root. Keep all real I/O in
    // this fixture; no ancestor outside tmp gets even a metadata lookup.
    const Owned = struct {
        threadlocal var prefix: []const u8 = "";

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (!std.mem.startsWith(u8, path, prefix) or opts.follow_symlinks) return error.FileNotFound;
            return std.testing.io.vtable.dirStatFile(userdata, dir, path, opts);
        }

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (!std.mem.startsWith(u8, path, prefix)) return error.FileNotFound;
            return std.testing.io.vtable.dirOpenFile(userdata, dir, path, opts);
        }
    };
    Owned.prefix = try std.mem.concat(a, u8, &.{ root, std.fs.path.sep_str });
    defer Owned.prefix = "";
    var table = owned_io.vtable.*;
    table.dirStatFile = Owned.stat;
    table.dirOpenFile = Owned.open;
    const io: Io = .{ .userdata = owned_io.userdata, .vtable = &table };

    try tmp.dir.createDirPath(owned_io, "profile");
    try tmp.dir.createDirPath(owned_io, "outer/project/.pi");
    try tmp.dir.writeFile(owned_io, .{ .sub_path = "profile/AGENTS.override.md", .data = "\xef\xbb\xbfprofile override" });
    try tmp.dir.writeFile(owned_io, .{ .sub_path = "profile/AGENTS.md", .data = "not the winner" });
    try tmp.dir.writeFile(owned_io, .{ .sub_path = "profile/SYSTEM.md", .data = "profile system" });
    try tmp.dir.writeFile(owned_io, .{ .sub_path = "profile/APPEND_SYSTEM.md", .data = "profile append" });
    try tmp.dir.writeFile(owned_io, .{ .sub_path = "outer/CLAUDE.md", .data = "outer fallback" });
    try tmp.dir.writeFile(owned_io, .{ .sub_path = "outer/project/AGENTS.md", .data = "project context" });
    try tmp.dir.writeFile(owned_io, .{ .sub_path = "outer/project/.pi/SYSTEM.md", .data = "project system" });
    try tmp.dir.writeFile(owned_io, .{ .sub_path = "outer/project/.pi/APPEND_SYSTEM.md", .data = "project append" });

    var trusted = try discoverOptions(gpa, io, cwd, profile, true, true);
    defer trusted.deinit(gpa);
    try t.expectEqual(@as(usize, 3), trusted.files.len);
    try t.expectEqualStrings("profile override", trusted.files[0].content);
    try t.expectEqual(ContextKind.claude, trusted.files[1].kind);
    try t.expectEqualStrings("outer fallback", trusted.files[1].content);
    try t.expectEqualStrings("project context", trusted.files[2].content);
    try t.expectEqualStrings("project system", trusted.system_override.?);

    var untrusted = try discoverOptions(gpa, io, cwd, profile, false, true);
    defer untrusted.deinit(gpa);
    try t.expectEqual(@as(usize, 1), untrusted.files.len);
    try t.expectEqualStrings("profile override", untrusted.files[0].content);
    try t.expectEqualStrings("profile system", untrusted.system_override.?);
    try t.expectEqualStrings("profile append", untrusted.append_system);

    try tmp.dir.writeFile(owned_io, .{ .sub_path = "profile/AGENTS.override.md", .data = "invalid\x00profile" });
    try tmp.dir.writeFile(owned_io, .{ .sub_path = "outer/CLAUDE.md", .data = "invalid\x00outer" });
    try tmp.dir.writeFile(owned_io, .{ .sub_path = "outer/project/AGENTS.md", .data = "invalid\x00project" });
    try tmp.dir.writeFile(owned_io, .{ .sub_path = "outer/project/.pi/SYSTEM.md", .data = "updated project system" });
    try t.expectError(error.InvalidContextEncoding, discoverOptions(gpa, io, cwd, profile, true, true));

    var disabled = try discoverOptions(gpa, io, cwd, profile, true, false);
    defer disabled.deinit(gpa);
    try t.expectEqual(@as(usize, 0), disabled.files.len);
    try t.expectEqualStrings("updated project system", disabled.system_override.?);
    try t.expectEqualStrings("profile append\n\nproject append", disabled.append_system);
}

test "context override wins, BOM is stripped and prompt files require explicit syntax" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var path: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = path[0..try tmp.dir.realPath(io, &path)];
    try tmp.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "other" });
    try tmp.dir.writeFile(io, .{ .sub_path = "AGENTS.override.md", .data = "\xef\xbb\xbfpriority" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.md", .data = "invalid\x00text" });
    var bundle = try discoverOptions(std.testing.allocator, io, dir, dir, false, true);
    defer bundle.deinit(std.testing.allocator);
    try std.testing.expectEqual(1, bundle.files.len);
    try std.testing.expectEqualStrings("priority", bundle.files[0].content);
    try std.testing.expectEqualStrings("AGENTS.md", try promptInput(a, io, dir, "AGENTS.md"));
    try std.testing.expectEqualStrings("@AGENTS.md", try promptInput(a, io, dir, "@@AGENTS.md"));
    try std.testing.expectEqualStrings("other", try promptInput(a, io, dir, "@AGENTS.md"));
    try std.testing.expectError(error.InvalidContextEncoding, promptInput(a, io, dir, "@bad.md"));
    try std.testing.expectError(error.ExpectedPromptFile, promptInput(a, io, dir, "@."));
    try std.testing.expectError(error.FileNotFound, promptInput(a, io, dir, "@absent.md"));
}
