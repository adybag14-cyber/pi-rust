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
                    // Either spelling of the consumed ordinary directory may
                    // carry its one native trailing separator.
                    if (isConsumedProfileDirectory(path, profile) or isConsumedProfileDirectory(profile, path)) continue;
                }
                try tryContext(gpa, io, path, &files);
            }
        }
        // The profile's identical conventional append was already collected.
        if (global_dir == null or
            (!isConsumedProfileDirectory(cwd, global_dir.?) and !isConsumedProfileDirectory(global_dir.?, cwd)))
            try appendSystemFile(gpa, io, cwd, discovered_appends);
        if (include_system or include_append_system) {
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
                        if (!isConsumedProfileDirectory(local, gdir) and !isConsumedProfileDirectory(cwd, gdir) and
                            !isConsumedProfileDirectory(gdir, cwd))
                            system_override = try loadOptional(gpa, io, gdir, "SYSTEM.md");
                    }
                }
            }
            if (global_dir == null or !isConsumedProfileDirectory(local, global_dir.?))
                try appendSystemFile(gpa, io, local, discovered_appends);
        }
    }
    const joined = try std.mem.join(gpa, "\n\n", append_parts.items);
    errdefer gpa.free(joined);
    return .{ .files = try files.toOwnedSlice(gpa), .system_override = system_override, .append_system = joined };
}

// A profile with one trailing platform separator can name the same already
// consumed ordinary ancestor. Do not resolve or otherwise alias it.
fn isConsumedProfileDirectory(ancestor: []const u8, profile: []const u8) bool {
    if (std.mem.eql(u8, ancestor, profile)) return true;
    const sep = std.fs.path.sep_str[0];
    if (profile.len == 0 or !std.fs.path.isSep(profile[profile.len - 1]) or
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
            // Empty validated bodies contribute no text or separator.
            if (value.len == 0) {
                gpa.free(value);
                return;
            }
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
    errdefer gpa.free(path);
    const data = try readContext(gpa, io, path, false) orelse {
        gpa.free(path);
        return false;
    };
    errdefer gpa.free(data);
    try out.append(gpa, .{
        .path = path,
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
    const max_bytes = 1024 * 1024;
    if (required and stat.size > max_bytes) return error.StreamTooLong;
    // The reader's limit is exclusive. For explicit @files, reserve one
    // bounded lookahead byte so an exact 1 MiB file can end at EOF.
    const read_limit: usize = if (required) max_bytes + 1 else max_bytes;
    const data = read: {
        // Keep the selected ordinary leaf check at the read-only open too.
        var file = try dir.openFile(io, path, .{
            .allow_directory = if (@import("builtin").os.tag == .windows) false else true,
            .follow_symlinks = false,
        });
        defer file.close(io);
        if (@import("builtin").os.tag == .windows) file.flags.nonblocking = true;
        var file_reader = file.reader(io, &.{});
        break :read file_reader.interface.allocRemainingAlignedSentinel(gpa, .limited(read_limit), .of(u8), null) catch |err| switch (err) {
            error.ReadFailed => return file_reader.err.?,
            error.OutOfMemory, error.StreamTooLong => |e| return e,
        };
    };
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

test "disabled conventional context inputs do not allocate an unused project path" {
    const t = std.testing;
    const plain = t.io;
    const fixture_base = if (@import("builtin").os.tag == .windows) "C:\\owned-context-fixture" else "/owned-context-fixture";
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = try std.fs.path.join(a, &.{ fixture_base, "work" });
    const profile = try std.fs.path.join(a, &.{ fixture_base, "profile" });

    const Probe = struct {
        threadlocal var expected: []const []const u8 = &.{};
        threadlocal var named_stats: usize = 0;
        threadlocal var denied: usize = 0;

        fn begin(next: []const []const u8) void {
            expected = next;
            named_stats = 0;
            denied = 0;
        }

        fn stat(_: ?*anyopaque, _: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (opts.follow_symlinks or named_stats == expected.len or !std.mem.eql(u8, path, expected[named_stats])) {
                denied += 1;
                return error.AccessDenied;
            }
            named_stats += 1;
            return error.FileNotFound;
        }

        fn open(_: ?*anyopaque, _: Io.Dir, _: []const u8, _: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            denied += 1;
            return error.AccessDenied;
        }

        fn check() !void {
            try std.testing.expectEqual(expected.len, named_stats);
            try std.testing.expectEqual(@as(usize, 0), denied);
        }
    };
    defer Probe.begin(&.{});
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.open;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };

    Probe.begin(&.{});
    var fail_first = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    const no_alloc = fail_first.allocator();
    var disabled = try discoverSnapshotInputs(no_alloc, io, cwd, profile, true, false, false, false);
    defer disabled.deinit(no_alloc);
    try Probe.check();
    try t.expect(!fail_first.has_induced_failure);
    try t.expectEqual(@as(usize, 0), fail_first.alloc_index);
    try t.expectEqual(@as(usize, 0), disabled.files.len);
    try t.expect(disabled.system_override == null);
    try t.expectEqualStrings("", disabled.append_system);

    // Record the existing optional misses without delegating to the host.
    const local = try std.fs.path.join(a, &.{ cwd, ".pi" });
    const local_system = try std.fs.path.join(a, &.{ local, "SYSTEM.md" });
    const cwd_system = try std.fs.path.join(a, &.{ cwd, "SYSTEM.md" });
    const profile_system = try std.fs.path.join(a, &.{ profile, "SYSTEM.md" });
    const profile_append = try std.fs.path.join(a, &.{ profile, "APPEND_SYSTEM.md" });
    const cwd_append = try std.fs.path.join(a, &.{ cwd, "APPEND_SYSTEM.md" });
    const local_append = try std.fs.path.join(a, &.{ local, "APPEND_SYSTEM.md" });
    const systems = [_][]const u8{ local_system, cwd_system, profile_system };
    const appends = [_][]const u8{ profile_append, cwd_append, local_append };
    const both = [_][]const u8{ profile_append, cwd_append, local_system, cwd_system, profile_system, local_append };
    for ([_]struct { system: bool, append: bool, order: []const []const u8 }{
        .{ .system = true, .append = false, .order = &systems },
        .{ .system = false, .append = true, .order = &appends },
        .{ .system = true, .append = true, .order = &both },
    }) |trial| {
        Probe.begin(trial.order);
        var result = try discoverSnapshotInputs(t.allocator, io, cwd, profile, true, false, trial.system, trial.append);
        defer result.deinit(t.allocator);
        try Probe.check();
        try t.expectEqual(@as(usize, 0), result.files.len);
        try t.expect(result.system_override == null);
        try t.expectEqualStrings("", result.append_system);
    }
}

test "trusted context consumes the same profile when only the working directory has a trailing separator" {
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
    const cwd = try std.fs.path.join(a, &.{ root, "outer", "current" });
    const cwd_trailing = try std.mem.concat(a, u8, &.{ cwd, std.fs.path.sep_str });
    const other_profile = try std.fs.path.join(a, &.{ root, "other-profile" });

    try tmp.dir.createDirPath(owned_io, "outer/current");
    try tmp.dir.createDirPath(owned_io, "other-profile");
    try tmp.dir.writeFile(owned_io, .{ .sub_path = "outer/current/AGENTS.override.md", .data = "current profile override" });
    try tmp.dir.writeFile(owned_io, .{ .sub_path = "outer/current/AGENTS.md", .data = "unused lower choice" });
    try tmp.dir.writeFile(owned_io, .{ .sub_path = "outer/CLAUDE.md", .data = "owned outer context" });
    try tmp.dir.writeFile(owned_io, .{ .sub_path = "other-profile/AGENTS.md", .data = "separate owner context" });

    const Probe = struct {
        threadlocal var allowed: [3][]const u8 = .{ "", "", "" };
        threadlocal var lower: []const u8 = "";
        threadlocal var stats: [3]usize = .{ 0, 0, 0 };
        threadlocal var opens: [3]usize = .{ 0, 0, 0 };
        threadlocal var blocked: usize = 0;

        fn slot(path: []const u8) ?usize {
            for (allowed, 0..) |candidate, i| {
                if (std.mem.eql(u8, path, candidate)) return i;
            }
            return null;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (opts.follow_symlinks or std.mem.eql(u8, path, lower)) {
                blocked += 1;
                return error.AccessDenied;
            }
            // Other named stat attempts see absence without touching the
            // actual fixture's parent directories or any unknown paths.
            const i = slot(path) orelse return error.FileNotFound;
            stats[i] += 1;
            if (stats[i] != 1) return error.AccessDenied;
            return std.testing.io.vtable.dirStatFile(userdata, dir, path, opts);
        }

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            const i = slot(path) orelse {
                blocked += 1;
                return error.AccessDenied;
            };
            if (opts.mode != .read_only) {
                blocked += 1;
                return error.AccessDenied;
            }
            opens[i] += 1;
            if (opens[i] != 1) return error.AccessDenied;
            return std.testing.io.vtable.dirOpenFile(userdata, dir, path, opts);
        }
    };
    Probe.allowed = .{
        try std.fs.path.join(a, &.{ cwd, "AGENTS.override.md" }),
        try std.fs.path.join(a, &.{ root, "outer", "CLAUDE.md" }),
        try std.fs.path.join(a, &.{ other_profile, "AGENTS.md" }),
    };
    Probe.lower = try std.fs.path.join(a, &.{ cwd, "AGENTS.md" });
    defer {
        Probe.allowed = .{ "", "", "" };
        Probe.lower = "";
    }
    const with_trailing = try std.fs.path.join(a, &.{ cwd_trailing, "AGENTS.override.md" });
    try t.expectEqualStrings(Probe.allowed[0], with_trailing);
    var table = owned_io.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.open;
    const io: Io = .{ .userdata = owned_io.userdata, .vtable = &table };

    const Trial = struct {
        cwd: []const u8,
        profile: []const u8,
        trusted: bool,
        include_files: bool,
        order: []const usize,
    };
    const bodies = [_][]const u8{ "current profile override", "owned outer context", "separate owner context" };
    const kinds = [_]ContextKind{ .agents, .claude, .agents };
    for ([_]Trial{
        .{ .cwd = cwd, .profile = cwd, .trusted = true, .include_files = true, .order = &.{ 0, 1 } },
        .{ .cwd = cwd_trailing, .profile = cwd, .trusted = true, .include_files = true, .order = &.{ 0, 1 } },
        .{ .cwd = cwd, .profile = other_profile, .trusted = true, .include_files = true, .order = &.{ 2, 1, 0 } },
        .{ .cwd = cwd_trailing, .profile = other_profile, .trusted = false, .include_files = true, .order = &.{2} },
        .{ .cwd = cwd_trailing, .profile = other_profile, .trusted = true, .include_files = false, .order = &.{} },
    }) |trial| {
        Probe.stats = .{ 0, 0, 0 };
        Probe.opens = .{ 0, 0, 0 };
        Probe.blocked = 0;
        var bundle = try discoverSnapshotInputs(gpa, io, trial.cwd, trial.profile, trial.trusted, trial.include_files, false, false);
        defer bundle.deinit(gpa);
        try t.expectEqual(trial.order.len, bundle.files.len);
        var counts: [3]usize = .{ 0, 0, 0 };
        for (trial.order, bundle.files) |i, file| {
            counts[i] += 1;
            try t.expectEqualStrings(Probe.allowed[i], file.path);
            try t.expectEqualStrings(bodies[i], file.content);
            try t.expectEqual(kinds[i], file.kind);
        }
        try t.expectEqualSlices(usize, &counts, &Probe.stats);
        try t.expectEqualSlices(usize, &counts, &Probe.opens);
        try t.expectEqual(@as(usize, 0), Probe.blocked);
    }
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

test "explicit prompt files accept exactly one MiB and still refuse oversized inputs" {
    const t = std.testing;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const max_bytes = 1024 * 1024;
    const fixture = try a.alloc(u8, max_bytes + 1);
    @memset(fixture, 'x');
    fixture[max_bytes - 1] = 'y';

    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = try std.fs.path.resolve(a, &.{buf[0..try tmp.dir.realPath(plain, &buf)]});
    const leaf = "SYSTEM.md";
    const explicit = "@" ++ leaf;
    const Probe = struct {
        threadlocal var owned_path: []const u8 = "";
        threadlocal var reported_size: ?u64 = null;
        threadlocal var stats: usize = 0;
        threadlocal var opens: usize = 0;

        fn reset(size: ?u64) void {
            reported_size = size;
            stats = 0;
            opens = 0;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (dir.handle != Io.Dir.cwd().handle or opts.follow_symlinks or !std.mem.eql(u8, path, owned_path)) return error.AccessDenied;
            stats += 1;
            var result = try t.io.vtable.dirStatFile(userdata, dir, path, opts);
            if (reported_size) |size| result.size = size;
            return result;
        }

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (dir.handle != Io.Dir.cwd().handle or opts.mode != .read_only or !std.mem.eql(u8, path, owned_path)) return error.AccessDenied;
            opens += 1;
            return t.io.vtable.dirOpenFile(userdata, dir, path, opts);
        }

        fn expectCalls(expected_opens: usize) !void {
            try t.expectEqual(@as(usize, 1), stats);
            try t.expectEqual(expected_opens, opens);
        }
    };
    Probe.owned_path = try std.fs.path.resolve(a, &.{ root, leaf });
    defer {
        Probe.owned_path = "";
        Probe.reset(null);
    }
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.open;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };

    try tmp.dir.writeFile(plain, .{ .sub_path = leaf, .data = fixture[0..max_bytes] });
    Probe.reset(null);
    try t.expectEqualStrings(fixture[0..max_bytes], try promptInput(a, io, root, explicit));
    try Probe.expectCalls(1);
    Probe.reset(null);
    try t.expectError(error.StreamTooLong, loadOptional(a, io, root, leaf));
    try Probe.expectCalls(1);

    try tmp.dir.writeFile(plain, .{ .sub_path = leaf, .data = fixture });
    Probe.reset(null);
    try t.expectError(error.StreamTooLong, promptInput(a, io, root, explicit));
    try Probe.expectCalls(0);
    // Model a stale size without changing the admitted path or performing a
    // race in the fixture: the stream limit must still reject the extra byte.
    Probe.reset(max_bytes);
    try t.expectError(error.StreamTooLong, promptInput(a, io, root, explicit));
    try Probe.expectCalls(1);

    @memcpy(fixture[0..3], "\xef\xbb\xbf");
    try tmp.dir.writeFile(plain, .{ .sub_path = leaf, .data = fixture[0..max_bytes] });
    Probe.reset(null);
    try t.expectEqualStrings(fixture[3..max_bytes], try promptInput(a, io, root, explicit));
    try Probe.expectCalls(1);
    fixture[max_bytes - 1] = 0xff;
    try tmp.dir.writeFile(plain, .{ .sub_path = leaf, .data = fixture[0..max_bytes] });
    Probe.reset(null);
    try t.expectError(error.InvalidContextEncoding, promptInput(a, io, root, explicit));
    try Probe.expectCalls(1);
}

test "ordinary conventional and explicit context keep the final read-only open no-follow" {
    const t = std.testing;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const leaf = "SYSTEM.md";
    const text = "Owned ordinary instruction";
    try tmp.dir.writeFile(plain, .{ .sub_path = leaf, .data = "\xef\xbb\xbf" ++ text });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = try std.fs.path.resolve(a, &.{buf[0..try tmp.dir.realPath(plain, &buf)]});

    const Probe = struct {
        threadlocal var path: []const u8 = "";
        threadlocal var stats: usize = 0;
        threadlocal var opens: usize = 0;

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, sub_path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (dir.handle != Io.Dir.cwd().handle or opts.follow_symlinks or !std.mem.eql(u8, sub_path, path)) return error.AccessDenied;
            stats += 1;
            return t.io.vtable.dirStatFile(userdata, dir, sub_path, opts);
        }

        fn open(userdata: ?*anyopaque, dir: Io.Dir, sub_path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            const allow_directory = @import("builtin").os.tag != .windows;
            if (dir.handle != Io.Dir.cwd().handle or opts.mode != .read_only or opts.follow_symlinks or
                opts.allow_directory != allow_directory or !std.mem.eql(u8, sub_path, path)) return error.AccessDenied;
            opens += 1;
            return t.io.vtable.dirOpenFile(userdata, dir, sub_path, opts);
        }

        fn reset() void {
            stats = 0;
            opens = 0;
        }

        fn expectOne() !void {
            try t.expectEqual(@as(usize, 1), stats);
            try t.expectEqual(@as(usize, 1), opens);
        }
    };
    Probe.path = try std.fs.path.join(a, &.{ root, leaf });
    defer {
        Probe.path = "";
        Probe.reset();
    }
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.open;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };

    Probe.reset();
    const conventional = try loadOptional(a, io, root, leaf) orelse return error.TestUnexpectedResult;
    try t.expectEqualStrings(text, conventional);
    try Probe.expectOne();

    Probe.reset();
    try t.expectEqualStrings(text, try promptInput(a, io, root, "@" ++ leaf));
    try Probe.expectOne();
}

test "empty conventional APPEND bodies do not add separators" {
    const t = std.testing;
    const gpa = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "profile");
    try tmp.dir.createDirPath(io, "work/.pi");

    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    const cwd = try std.fs.path.join(gpa, &.{ root, "work" });
    defer gpa.free(cwd);
    const profile = try std.fs.path.join(gpa, &.{ root, "profile" });
    defer gpa.free(profile);

    for ([_]struct {
        profile_body: []const u8,
        project_body: []const u8,
        cwd_body: ?[]const u8 = null,
        expected: []const u8,
    }{
        .{ .profile_body = "", .project_body = "\xef\xbb\xbf", .expected = "" },
        .{ .profile_body = "", .project_body = "Project append", .expected = "Project append" },
        .{ .profile_body = "Profile append", .project_body = "Project append", .expected = "Profile append\n\nProject append" },
        .{ .profile_body = " \n", .project_body = "\xef\xbb\xbf", .expected = " \n" },
        .{ .profile_body = "Profile append", .project_body = "Project append", .cwd_body = "CWD append", .expected = "Profile append\n\nCWD append\n\nProject append" },
    }) |example| {
        try tmp.dir.writeFile(io, .{ .sub_path = "profile/APPEND_SYSTEM.md", .data = example.profile_body });
        try tmp.dir.writeFile(io, .{ .sub_path = "work/.pi/APPEND_SYSTEM.md", .data = example.project_body });
        if (example.cwd_body) |body| try tmp.dir.writeFile(io, .{ .sub_path = "work/APPEND_SYSTEM.md", .data = body });

        // No ordinary context ancestors or SYSTEM candidates are admitted here.
        var bundle = try discoverSnapshotInputs(gpa, io, cwd, profile, true, false, false, true);
        defer bundle.deinit(gpa);
        try t.expectEqualStrings(example.expected, bundle.append_system);
    }

    try tmp.dir.writeFile(io, .{ .sub_path = "work/.pi/APPEND_SYSTEM.md", .data = "\xff" });
    try t.expectError(error.InvalidContextEncoding, discoverSnapshotInputs(gpa, io, cwd, profile, true, false, false, true));
}

test "conventional SYSTEM and APPEND inputs do not repeat a profile when only CWD has a trailing separator" {
    const t = std.testing;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Probe = struct {
        const Leaf = enum { cwd_system, local_system, profile_system, cwd_append, local_append, profile_append };
        const paths_len = 6;
        threadlocal var paths: [paths_len][]const u8 = .{ "", "", "", "", "", "" };
        threadlocal var stats: [12]Leaf = undefined;
        threadlocal var opens: [12]Leaf = undefined;
        threadlocal var stat_count: usize = 0;
        threadlocal var open_count: usize = 0;

        fn leaf(path: []const u8) ?Leaf {
            for (paths, 0..) |known, index| {
                if (std.mem.eql(u8, path, known)) return @as(Leaf, @enumFromInt(index));
            }
            return null;
        }

        fn stat(userdata: ?*anyopaque, directory: Io.Dir, path: []const u8, options: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (directory.handle != Io.Dir.cwd().handle or options.follow_symlinks) return error.AccessDenied;
            const selected = leaf(path) orelse return error.AccessDenied;
            if (stat_count == stats.len) return error.AccessDenied;
            stats[stat_count] = selected;
            stat_count += 1;
            return t.io.vtable.dirStatFile(userdata, directory, path, options);
        }

        fn open(userdata: ?*anyopaque, directory: Io.Dir, path: []const u8, options: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (directory.handle != Io.Dir.cwd().handle or options.mode != .read_only) return error.AccessDenied;
            const selected = leaf(path) orelse return error.AccessDenied;
            if (open_count == opens.len) return error.AccessDenied;
            opens[open_count] = selected;
            open_count += 1;
            return t.io.vtable.dirOpenFile(userdata, directory, path, options);
        }

        const Flags = struct { trusted: bool = true, system: bool = true, append: bool = true };
        const Expected = struct {
            system: ?[]const u8 = null,
            append: []const u8 = "",
            stats: []const Leaf,
            opens: []const Leaf = &.{},
        };

        fn check(io: Io, cwd: []const u8, profile: []const u8, flags: Flags, expected: Expected) !void {
            stat_count = 0;
            open_count = 0;
            var bundle = try discoverSnapshotInputs(t.allocator, io, cwd, profile, flags.trusted, false, flags.system, flags.append);
            defer bundle.deinit(t.allocator);
            try t.expectEqual(@as(usize, 0), bundle.files.len);
            if (expected.system) |body| {
                try t.expectEqualStrings(body, bundle.system_override orelse return error.TestUnexpectedResult);
            } else {
                try t.expect(bundle.system_override == null);
            }
            try t.expectEqualStrings(expected.append, bundle.append_system);
            try t.expectEqualSlices(Leaf, expected.stats, stats[0..stat_count]);
            try t.expectEqualSlices(Leaf, expected.opens, opens[0..open_count]);
        }
    };

    try tmp.dir.createDirPath(plain, "work/.pi");
    try tmp.dir.createDirPath(plain, "distinct");
    try tmp.dir.writeFile(plain, .{ .sub_path = "work/APPEND_SYSTEM.md", .data = "shared append" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "work/.pi/APPEND_SYSTEM.md", .data = "local append" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "distinct/APPEND_SYSTEM.md", .data = "distinct append" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "distinct/SYSTEM.md", .data = "distinct system" });
    var root_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(plain, &root_buf)];
    const cwd = try std.fs.path.join(a, &.{ root, "work" });
    const cwd_trailing = try std.mem.concat(a, u8, &.{ cwd, std.fs.path.sep_str });
    const local = try std.fs.path.join(a, &.{ cwd, ".pi" });
    const distinct = try std.fs.path.join(a, &.{ root, "distinct" });
    Probe.paths = .{
        try std.fs.path.join(a, &.{ cwd, "SYSTEM.md" }),
        try std.fs.path.join(a, &.{ local, "SYSTEM.md" }),
        try std.fs.path.join(a, &.{ distinct, "SYSTEM.md" }),
        try std.fs.path.join(a, &.{ cwd, "APPEND_SYSTEM.md" }),
        try std.fs.path.join(a, &.{ local, "APPEND_SYSTEM.md" }),
        try std.fs.path.join(a, &.{ distinct, "APPEND_SYSTEM.md" }),
    };
    defer Probe.paths = .{ "", "", "", "", "", "" };
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.open;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };

    // CWD-only trailing is the new case; literal same and profile-only
    // trailing must keep their original exactly-once and absence behavior.
    for ([_]struct { working: []const u8, profile: []const u8 }{
        .{ .working = cwd_trailing, .profile = cwd },
        .{ .working = cwd, .profile = cwd },
        .{ .working = cwd, .profile = cwd_trailing },
    }) |paths| {
        try Probe.check(io, paths.working, paths.profile, .{}, .{
            .append = "shared append\n\nlocal append",
            .stats = &.{ .cwd_append, .local_system, .cwd_system, .local_append },
            .opens = &.{ .cwd_append, .local_append },
        });
    }
    try Probe.check(io, cwd_trailing, distinct, .{}, .{
        .system = "distinct system",
        .append = "distinct append\n\nshared append\n\nlocal append",
        .stats = &.{ .profile_append, .cwd_append, .local_system, .cwd_system, .profile_system, .local_append },
        .opens = &.{ .profile_append, .cwd_append, .profile_system, .local_append },
    });
    try Probe.check(io, cwd_trailing, distinct, .{ .trusted = false }, .{
        .system = "distinct system",
        .append = "distinct append",
        .stats = &.{ .profile_system, .profile_append },
        .opens = &.{ .profile_system, .profile_append },
    });

    try Probe.check(io, cwd_trailing, cwd, .{ .system = false }, .{
        .append = "shared append\n\nlocal append",
        .stats = &.{ .cwd_append, .local_append },
        .opens = &.{ .cwd_append, .local_append },
    });
    try Probe.check(io, cwd_trailing, cwd, .{ .append = false }, .{
        .stats = &.{ .local_system, .cwd_system },
    });

    // A present .pi SYSTEM still wins before the admitted CWD/profile.
    try tmp.dir.writeFile(plain, .{ .sub_path = "work/.pi/SYSTEM.md", .data = "local winner" });
    try tmp.dir.writeFile(plain, .{ .sub_path = "work/SYSTEM.md", .data = "lower winner" });
    try Probe.check(io, cwd_trailing, cwd, .{}, .{
        .system = "local winner",
        .append = "shared append\n\nlocal append",
        .stats = &.{ .cwd_append, .local_system, .local_append },
        .opens = &.{ .cwd_append, .local_system, .local_append },
    });
}

test "ordinary trailing Windows slash consumes only the already selected context profile" {
    const t = std.testing;
    const plain = t.io;
    const windows = @import("builtin").os.tag == .windows;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();

    // On POSIX the final backslash is a real byte in this second name.
    const distinct = if (windows) "different-profile" else "work\\";
    try tmp.dir.createDirPath(plain, "work");
    try tmp.dir.createDirPath(plain, distinct);
    const leaves = [_]struct { dir: []const u8, name: []const u8, data: []const u8 }{
        .{ .dir = "work", .name = "AGENTS.md", .data = "Working context" },
        .{ .dir = "work", .name = "APPEND_SYSTEM.md", .data = "Working append" },
        .{ .dir = distinct, .name = "AGENTS.md", .data = "Distinct context" },
        .{ .dir = distinct, .name = "APPEND_SYSTEM.md", .data = "Distinct append" },
        .{ .dir = distinct, .name = "SYSTEM.md", .data = "Distinct fallback" },
    };
    for (leaves) |leaf| try tmp.dir.writeFile(plain, .{
        .sub_path = try std.fs.path.join(a, &.{ leaf.dir, leaf.name }),
        .data = leaf.data,
    });

    const Probe = struct {
        const names = [_][]const u8{ "AGENTS.md", "SYSTEM.md", "APPEND_SYSTEM.md" };
        threadlocal var owned: [2 * names.len][]const u8 = .{ "", "", "", "", "", "" };
        threadlocal var stats: [names.len]usize = .{ 0, 0, 0 };
        threadlocal var opens: [names.len]usize = .{ 0, 0, 0 };

        fn slot(path: []const u8) ?usize {
            for (owned, 0..) |candidate, index| {
                if (std.mem.eql(u8, path, candidate)) return index % names.len;
            }
            return null;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (dir.handle != Io.Dir.cwd().handle or opts.follow_symlinks) return error.AccessDenied;
            // Other conventional names and ancestors are absent in this test,
            // without reading anything outside the selected test leaves.
            const index = slot(path) orelse return error.FileNotFound;
            stats[index] += 1;
            return t.io.vtable.dirStatFile(userdata, dir, path, opts);
        }

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (dir.handle != Io.Dir.cwd().handle or opts.mode != .read_only) return error.AccessDenied;
            const index = slot(path) orelse return error.AccessDenied;
            opens[index] += 1;
            return t.io.vtable.dirOpenFile(userdata, dir, path, opts);
        }

        fn check(
            alloc: std.mem.Allocator,
            io: Io,
            cwd: []const u8,
            profile: []const u8,
            same: bool,
        ) !void {
            stats = .{ 0, 0, 0 };
            opens = .{ 0, 0, 0 };
            for ([_][]const u8{ cwd, profile }, 0..) |dir, group| {
                for (names, 0..) |name, index| {
                    owned[group * names.len + index] = try std.fs.path.join(alloc, &.{ dir, name });
                }
            }
            var snapshot = try discoverSnapshotInputs(t.allocator, io, cwd, profile, true, true, true, true);
            defer snapshot.deinit(t.allocator);
            try t.expectEqual(@as(usize, if (same) 1 else 2), snapshot.files.len);
            try t.expectEqualStrings(owned[names.len], snapshot.files[0].path);
            try t.expectEqualStrings(if (same) "Working context" else "Distinct context", snapshot.files[0].content);
            if (same) {
                try t.expect(snapshot.system_override == null);
                try t.expectEqualStrings("Working append", snapshot.append_system);
                try t.expectEqualSlices(usize, &.{ 1, 1, 1 }, &stats);
                try t.expectEqualSlices(usize, &.{ 1, 0, 1 }, &opens);
            } else {
                try t.expectEqualStrings(owned[0], snapshot.files[1].path);
                try t.expectEqualStrings("Working context", snapshot.files[1].content);
                try t.expectEqualStrings("Distinct fallback", snapshot.system_override orelse return error.TestUnexpectedResult);
                try t.expectEqualStrings("Distinct append\n\nWorking append", snapshot.append_system);
                try t.expectEqualSlices(usize, &.{ 2, 2, 2 }, &stats);
                try t.expectEqualSlices(usize, &.{ 2, 1, 2 }, &opens);
            }
        }
    };
    defer Probe.owned = .{ "", "", "", "", "", "" };
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.open;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(plain, &buf)];
    const cwd = try std.fs.path.join(a, &.{ root, "work" });
    const profile = try std.fs.path.join(a, &.{ root, distinct });
    if (windows) {
        const trailing = try std.mem.concat(a, u8, &.{ cwd, "/" });
        try Probe.check(a, io, cwd, trailing, true);
        try Probe.check(a, io, trailing, cwd, true);
        const distinct_trailing = try std.mem.concat(a, u8, &.{ profile, "/" });
        try Probe.check(a, io, cwd, distinct_trailing, false);
    } else {
        try Probe.check(a, io, cwd, profile, false);
    }
}

test "ordinary context override retains its joined path and frees it on failure" {
    const t = std.testing;
    const plain = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(plain, &root_buf)];
    const selected = try std.fs.path.join(t.allocator, &.{ root, "AGENTS.override.md" });
    defer t.allocator.free(selected);
    const body = "owned override body";
    try tmp.dir.writeFile(plain, .{ .sub_path = "AGENTS.override.md", .data = body });
    try tmp.dir.writeFile(plain, .{ .sub_path = "AGENTS.md", .data = "unused owned fallback" });

    const Probe = struct {
        threadlocal var allowed: []const u8 = "";
        threadlocal var absent: bool = false;
        threadlocal var pointer: usize = 0;
        threadlocal var stats: usize = 0;
        threadlocal var opens: usize = 0;
        threadlocal var denied: usize = 0;

        fn reset(path: []const u8, missing: bool) void {
            allowed = path;
            absent = missing;
            pointer = 0;
            stats = 0;
            opens = 0;
            denied = 0;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (opts.follow_symlinks or !std.mem.eql(u8, path, allowed)) {
                denied += 1;
                return error.AccessDenied;
            }
            pointer = @intFromPtr(path.ptr);
            stats += 1;
            if (absent) return error.FileNotFound;
            return std.testing.io.vtable.dirStatFile(userdata, dir, path, opts);
        }

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (absent or !std.mem.eql(u8, path, allowed) or opts.mode != .read_only) {
                denied += 1;
                return error.AccessDenied;
            }
            opens += 1;
            return std.testing.io.vtable.dirOpenFile(userdata, dir, path, opts);
        }

        fn check(want_opens: usize) !void {
            try std.testing.expectEqual(@as(usize, 1), stats);
            try std.testing.expectEqual(want_opens, opens);
            try std.testing.expectEqual(@as(usize, 0), denied);
        }
    };
    defer Probe.reset("", false);
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.open;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };

    Probe.reset(selected, false);
    var measured = t.FailingAllocator.init(t.allocator, .{});
    {
        const measured_alloc = measured.allocator();
        var files: std.ArrayList(ContextFile) = .empty;
        defer {
            for (files.items) |*file| file.deinit(measured_alloc);
            files.deinit(measured_alloc);
        }
        try tryContext(measured_alloc, io, root, &files);
        try Probe.check(1);
        try t.expectEqual(@as(usize, 1), files.items.len);
        try t.expectEqualStrings(selected, files.items[0].path);
        try t.expectEqualStrings(body, files.items[0].content);
        try t.expectEqual(ContextKind.agents, files.items[0].kind);
        try t.expectEqual(Probe.pointer, @intFromPtr(files.items[0].path.ptr));
    }
    try t.expectEqual(measured.allocated_bytes, measured.freed_bytes);
    try t.expect(measured.alloc_index > 0);

    // An empty output list needs its first allocation after the read.
    Probe.reset(selected, false);
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = measured.alloc_index - 1 });
    const failure_alloc = failing.allocator();
    var rejected: std.ArrayList(ContextFile) = .empty;
    defer {
        for (rejected.items) |*file| file.deinit(failure_alloc);
        rejected.deinit(failure_alloc);
    }
    try t.expectError(error.OutOfMemory, tryContext(failure_alloc, io, root, &rejected));
    try Probe.check(1);
    try t.expect(failing.has_induced_failure);
    try t.expectEqual(@as(usize, 0), rejected.items.len);
    try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);

    // Supply optional absence through the existing stat hook, not by
    // deleting or replacing a fixture file.
    Probe.reset(selected, true);
    var absence_allocator = t.FailingAllocator.init(t.allocator, .{});
    const missing_alloc = absence_allocator.allocator();
    var absent: std.ArrayList(ContextFile) = .empty;
    defer {
        for (absent.items) |*file| file.deinit(missing_alloc);
        absent.deinit(missing_alloc);
    }
    try t.expect(!try tryLoad(missing_alloc, io, root, "AGENTS.override.md", .agents, &absent));
    try Probe.check(0);
    try t.expectEqual(@as(usize, 0), absent.items.len);
    try t.expectEqual(absence_allocator.allocated_bytes, absence_allocator.freed_bytes);
}
