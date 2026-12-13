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
    var files: std.ArrayList(ContextFile) = .empty;
    errdefer {
        for (files.items) |*f| f.deinit(gpa);
        files.deinit(gpa);
    }

    var system_override: ?[]u8 = null;
    errdefer if (system_override) |s| gpa.free(s);
    var append_parts: std.ArrayList([]const u8) = .empty;
    defer {
        for (append_parts.items) |p| gpa.free(p);
        append_parts.deinit(gpa);
    }

    if (global_dir) |gdir| {
        if (include_files) try tryContext(gpa, io, gdir, &files);
        try systemFiles(gpa, io, gdir, &system_override, &append_parts);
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
                if (global_dir != null and std.mem.eql(u8, path, global_dir.?)) continue;
                try tryContext(gpa, io, path, &files);
            }
        }
        // Legacy cwd files are lower priority than Pi's .pi/ directory.
        try systemFiles(gpa, io, cwd, &system_override, &append_parts);
        const local = try std.fs.path.join(gpa, &.{ cwd, ".pi" });
        defer gpa.free(local);
        try systemFiles(gpa, io, local, &system_override, &append_parts);
    }
    const joined = try std.mem.join(gpa, "\n\n", append_parts.items);
    errdefer gpa.free(joined);
    return .{ .files = try files.toOwnedSlice(gpa), .system_override = system_override, .append_system = joined };
}

fn tryContext(gpa: std.mem.Allocator, io: Io, dir: []const u8, out: *std.ArrayList(ContextFile)) !void {
    for ([_][]const u8{ "AGENTS.override.md", "AGENTS.md", "AGENTS.MD" }) |name| {
        if (try tryLoad(gpa, io, dir, name, .agents, out)) return;
    }
    for ([_][]const u8{ "CLAUDE.md", "CLAUDE.MD" }) |name| {
        if (try tryLoad(gpa, io, dir, name, .claude, out)) return;
    }
}

fn systemFiles(gpa: std.mem.Allocator, io: Io, dir: []const u8, system: *?[]u8, parts: *std.ArrayList([]const u8)) !void {
    if (try loadOptional(gpa, io, dir, "SYSTEM.md")) |value| {
        if (system.*) |old| gpa.free(old);
        system.* = value;
    }
    if (try loadOptional(gpa, io, dir, "APPEND_SYSTEM.md")) |value| {
        errdefer gpa.free(value);
        try parts.append(gpa, value);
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
