//! A single, private draft exchange for an explicitly chosen local editor.
//! No shell, PATH lookup, config discovery, model call, or draft submission.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");
const limit = 64 * 1024;
const leaf = "draft.txt";
const prefix = "pi-editor-";
const name_len = prefix.len + 32;

pub fn validProgram(path: []const u8) bool {
    if (path.len == 0 or path.len > 4096 or !std.unicode.utf8ValidateSlice(path) or
        !std.fs.path.isAbsolute(path)) return false;
    for (path) |b| if (b < 0x20 or b == 0x7f) return false;
    if (comptime builtin.os.tag == .windows) {
        // No UNC, device namespaces, shell scripts, or alternate streams.
        if (path.len < 7 or !std.ascii.isAlphabetic(path[0]) or path[1] != ':' or
            (path[2] != '\\' and path[2] != '/') or std.mem.indexOfScalar(u8, path[2..], ':') != null or
            !std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".exe")) return false;
    }
    var parts = std.mem.tokenizeAny(u8, path, if (builtin.os.tag == .windows) "/\\" else "/");
    while (parts.next()) |part| if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    return true;
}

fn validText(text: []const u8) bool {
    if (text.len > limit or !std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |b| if ((b < 0x20 and b != '\t' and b != '\r' and b != '\n') or b == 0x7f) return false;
    return !@import("../agent/transcript.zig").containsLogin(text);
}

fn privateMode(comptime folder: bool) Io.File.Permissions {
    return if (comptime @hasDecl(Io.File.Permissions, "fromMode"))
        .fromMode(if (folder) 0o700 else 0o600)
    else if (folder) .default_dir else .default_file;
}

pub const Draft = struct {
    parent: Io.Dir,
    directory: Io.Dir,
    name: [name_len]u8,

    pub fn create(io: Io, profile: []const u8, initial: []const u8) !Draft {
        if (!validText(initial) or !std.fs.path.isAbsolute(profile)) return error.InvalidExternalDraft;
        const parent = try Io.Dir.openDirAbsolute(io, profile, .{ .follow_symlinks = false });
        errdefer parent.close(io);
        var random: [16]u8 = undefined;
        try io.randomSecure(&random);
        var name: [name_len]u8 = undefined;
        @memcpy(name[0..prefix.len], prefix);
        @memcpy(name[prefix.len..], &std.fmt.bytesToHex(random, .lower));
        try parent.createDir(io, &name, privateMode(true));
        errdefer parent.deleteDir(io, &name) catch {};
        const dir = try parent.openDir(io, &name, .{ .follow_symlinks = false });
        errdefer dir.close(io);
        const opened = try dir.stat(io);
        const named = try parent.statFile(io, &name, .{ .follow_symlinks = false });
        if (opened.kind != .directory or named.kind != .directory or opened.inode != named.inode)
            return error.ExternalDraftPathChanged;
        {
            const file = try dir.createFile(io, leaf, .{
                .exclusive = true,
                .permissions = privateMode(false),
                .resolve_beneath = true,
            });
            errdefer dir.deleteFile(io, leaf) catch {};
            defer file.close(io);
            try file.writeStreamingAll(io, initial);
        }
        return .{ .parent = parent, .directory = dir, .name = name };
    }

    pub fn close(self: Draft, io: Io) void {
        // Remove only our fixed leaf and empty directory, never a tree or
        // an editor-created unknown object. Do not follow a replaced name.
        self.directory.deleteFile(io, leaf) catch {};
        const opened = self.directory.stat(io) catch null;
        const named = self.parent.statFile(io, &self.name, .{ .follow_symlinks = false }) catch null;
        self.directory.close(io);
        if (opened != null and named != null and named.?.kind == .directory and opened.?.inode == named.?.inode)
            self.parent.deleteDir(io, &self.name) catch {};
        self.parent.close(io);
    }

    pub fn read(self: Draft, a: Allocator, io: Io) ![]u8 {
        const named = try self.directory.statFile(io, leaf, .{ .follow_symlinks = false });
        if (!admitted(named)) return error.InvalidExternalDraft;
        const handle = try self.directory.openFile(io, leaf, .{
            .mode = .read_only,
            .allow_directory = false,
            .follow_symlinks = false,
            .resolve_beneath = true,
        });
        const version = builtin.zig_version;
        const file = if (comptime builtin.os.tag == .windows and version.major == 0 and version.minor == 16 and version.patch == 0) adjusted: {
            var value = handle;
            value.flags.nonblocking = true;
            break :adjusted value;
        } else handle;
        defer file.close(io);
        const opened = try file.stat(io);
        if (!same(named, opened)) return error.ExternalDraftPathChanged;
        var buffer: [4096]u8 = undefined;
        var reader: Io.File.Reader = .init(file, io, &buffer);
        const text = try reader.interface.allocRemaining(a, .limited(limit + 1));
        errdefer a.free(text);
        const after = try self.directory.statFile(io, leaf, .{ .follow_symlinks = false });
        if (!same(opened, after) or !same(opened, try file.stat(io)) or text.len != after.size)
            return error.ExternalDraftPathChanged;
        if (!validText(text)) return error.InvalidExternalDraft;
        return text;
    }

    fn admitted(meta: Io.File.Stat) bool {
        return meta.kind == .file and meta.nlink == 1 and meta.size <= limit;
    }

    fn same(left: Io.File.Stat, right: Io.File.Stat) bool {
        return admitted(left) and admitted(right) and left.inode == right.inode and left.size == right.size and
            std.meta.eql(left.mtime, right.mtime);
    }
};

/// Directly wait on the owner-selected executable. It sees only the one
/// fixed filename in the opened private directory and only an allowlisted
/// local display environment, never provider keys or project settings.
pub fn run(a: Allocator, io: Io, profile: []const u8, program: []const u8, original: []const u8, env: *const std.process.Environ.Map) !?[]u8 {
    if (!validProgram(program)) return error.InvalidExternalEditor;
    const stat = try Io.Dir.cwd().statFile(io, program, .{ .follow_symlinks = false });
    if (stat.kind != .file) return error.InvalidExternalEditor;
    const staged = try Draft.create(io, profile, original);
    defer staged.close(io);
    var child_env = std.process.Environ.Map.init(a);
    defer child_env.deinit();
    for ([_][]const u8{
        "SystemRoot", "WINDIR",    "HOME", "USERPROFILE", "TEMP",    "TMP",             "TMPDIR",
        "TERM",       "COLORTERM", "LANG", "LC_ALL",      "DISPLAY", "WAYLAND_DISPLAY", "XDG_RUNTIME_DIR",
    }) |name| if (env.get(name)) |value| try child_env.put(name, value);
    var child = try std.process.spawn(io, .{
        .argv = &.{ program, leaf },
        .cwd = .{ .dir = staged.directory },
        .environ_map = &child_env,
        // First support editors with their own window and wait semantics.
        // No child inherits the active composer's interactive byte stream.
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer child.kill(io);
    const term = try child.wait(io);
    if (term != .exited or term.exited != 0) return null;
    const edited = try staged.read(a, io);
    if (std.mem.eql(u8, edited, original)) {
        a.free(edited);
        return null;
    }
    return edited;
}

test "external draft file interchange is isolated and rejects unsafe returned bytes" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const a = t.allocator;
    const io = t.io;
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(io, &buffer)];
    try tmp.dir.writeFile(io, .{ .sub_path = "unrelated.txt", .data = "retained" });
    try t.expectError(error.InvalidExternalDraft, Draft.create(a, io, root, "/login example-secret"));
    const name = transaction: {
        const value = try Draft.create(a, io, root, "prior π");
        defer value.close(io);
        const original = try value.read(a, io);
        defer a.free(original);
        try t.expectEqualStrings("prior π", original);
        try value.directory.writeFile(io, .{ .sub_path = leaf, .data = "next draft" });
        const edited = try value.read(a, io);
        defer a.free(edited);
        try t.expectEqualStrings("next draft", edited);
        try value.directory.writeFile(io, .{ .sub_path = leaf, .data = "bad\x1b[H" });
        try t.expectError(error.InvalidExternalDraft, value.read(a, io));
        break :transaction value.name;
    };
    try t.expectError(error.FileNotFound, tmp.dir.statFile(io, &name, .{}));
    const untouched = try tmp.dir.readFileAlloc(io, "unrelated.txt", a, .limited(40));
    defer a.free(untouched);
    try t.expectEqualStrings("retained", untouched);
}

test "external editor path is an explicit ordinary executable name, not a shell command" {
    const t = std.testing;
    try t.expect(!validProgram("editor"));
    try t.expect(!validProgram("editor --flag"));
    if (comptime builtin.os.tag == .windows) {
        try t.expect(validProgram("C:\\Program Files\\Editor\\editor.EXE"));
        try t.expect(!validProgram("\\\\server\\editor.exe"));
        try t.expect(!validProgram("C:\\editor.cmd"));
        try t.expect(!validProgram("C:\\editor.exe:other"));
    } else {
        try t.expect(validProgram("/opt/local/bin/editor"));
        try t.expect(!validProgram("/opt/../editor"));
    }
}
