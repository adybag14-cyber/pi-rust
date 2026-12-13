//! Built-in coding tools: read, write, edit, bash, grep, find, ls.
const std = @import("std");
const Io = std.Io;
const builtin = @import("builtin");
const files = @import("files.zig");
const search = @import("search.zig");

pub const ToolResult = struct {
    content: []u8,
    is_error: bool,

    pub fn deinit(self: *ToolResult, gpa: std.mem.Allocator) void {
        gpa.free(self.content);
        self.* = undefined;
    }
};

pub const ToolContext = struct {
    gpa: std.mem.Allocator,
    io: Io,
    cwd: []const u8,
};

pub const ToolName = enum {
    read,
    write,
    edit,
    bash,
    grep,
    find,
    ls,

    pub fn fromString(s: []const u8) ?ToolName {
        inline for (std.meta.fields(ToolName)) |f| {
            if (std.mem.eql(u8, s, f.name)) return @enumFromInt(f.value);
        }
        return null;
    }

    pub fn asString(self: ToolName) []const u8 {
        return @tagName(self);
    }
};

pub const all_tool_names = [_][]const u8{ "read", "write", "edit", "bash", "grep", "find", "ls" };

pub const ToolFilter = struct {
    /// If non-null, only these tools are enabled.
    allow: ?[]const []const u8 = null,
    /// Tools to exclude (applied after allow).
    exclude: ?[]const []const u8 = null,
    no_tools: bool = false,
    read_only: bool = false,

    pub fn isEnabled(self: ToolFilter, name: []const u8) bool {
        if (self.no_tools) return false;
        const tool = ToolName.fromString(name) orelse return false;
        if (self.read_only and (tool == .write or tool == .edit or tool == .bash)) return false;
        if (self.allow) |a| {
            var found = false;
            for (a) |t| {
                if (matchGlob(t, name)) {
                    found = true;
                    break;
                }
            }
            if (!found) return false;
        }
        if (self.exclude) |ex| {
            for (ex) |t| {
                if (matchGlob(t, name)) return false;
            }
        }
        return true;
    }

    pub fn enabledNames(self: ToolFilter, gpa: std.mem.Allocator) ![]const []const u8 {
        var list: std.ArrayList([]const u8) = .empty;
        errdefer list.deinit(gpa);
        for (all_tool_names) |n| {
            if (self.isEnabled(n)) try list.append(gpa, n);
        }
        return try list.toOwnedSlice(gpa);
    }
};

const schema_read =
    \\{"type":"function","function":{"name":"read","description":"Read a UTF-8 text file, at most 2000 lines or 50 KiB. Use offset and limit for paging.","parameters":{"type":"object","properties":{"path":{"type":"string"},"offset":{"type":"integer","minimum":1,"description":"First line, 1-indexed"},"limit":{"type":"integer","minimum":1}},"required":["path"]}}}
;
const schema_write =
    \\{"type":"function","function":{"name":"write","description":"Write content to a file, creating parent directories as needed.","parameters":{"type":"object","properties":{"path":{"type":"string"},"content":{"type":"string"}},"required":["path","content"]}}}
;
const schema_edit =
    \\{"type":"function","function":{"name":"edit","description":"Apply unique, non-overlapping exact replacements against one original UTF-8 file in a single operation.","parameters":{"type":"object","properties":{"path":{"type":"string"},"edits":{"type":"array","minItems":1,"maxItems":256,"items":{"type":"object","properties":{"oldText":{"type":"string","minLength":1},"newText":{"type":"string"}},"required":["oldText","newText"]}}},"required":["path","edits"]}}}
;
const schema_bash =
    \\{"type":"function","function":{"name":"bash","description":"Run a shell command and return stdout, stderr, and exit code.","parameters":{"type":"object","properties":{"command":{"type":"string"}},"required":["command"]}}}
;
const schema_grep =
    \\{"type":"function","function":{"name":"grep","description":"Search source lines using a bounded regex subset (classes, anchors, groups, |, +, ?, *) or literal text. Up to 32 context lines either side.","parameters":{"type":"object","properties":{"pattern":{"type":"string"},"path":{"type":"string"},"glob":{"type":"string"},"ignoreCase":{"type":"boolean"},"literal":{"type":"boolean"},"context":{"type":"integer","minimum":0,"maximum":32},"limit":{"type":"integer","minimum":1}},"required":["pattern"]}}}
;
const schema_find =
    \\{"type":"function","function":{"name":"find","description":"Find files by glob-like pattern (* and **).","parameters":{"type":"object","properties":{"pattern":{"type":"string"},"path":{"type":"string"},"limit":{"type":"number"}},"required":["pattern"]}}}
;
const schema_ls =
    \\{"type":"function","function":{"name":"ls","description":"List directory entries.","parameters":{"type":"object","properties":{"path":{"type":"string"},"limit":{"type":"number"}},"required":[]}}}
;

fn schemaFor(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "read")) return schema_read;
    if (std.mem.eql(u8, name, "write")) return schema_write;
    if (std.mem.eql(u8, name, "edit")) return schema_edit;
    if (std.mem.eql(u8, name, "bash")) return schema_bash;
    if (std.mem.eql(u8, name, "grep")) return schema_grep;
    if (std.mem.eql(u8, name, "find")) return schema_find;
    if (std.mem.eql(u8, name, "ls")) return schema_ls;
    return null;
}

/// Full OpenAI tools array for enabled tools (caller frees).
pub fn toolSchemasJson(gpa: std.mem.Allocator, filter: ToolFilter) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "[");
    var first = true;
    for (all_tool_names) |n| {
        if (!filter.isEnabled(n)) continue;
        const s = schemaFor(n) orelse continue;
        if (!first) try out.append(gpa, ',');
        first = false;
        try out.appendSlice(gpa, s);
    }
    try out.appendSlice(gpa, "]");
    return try out.toOwnedSlice(gpa);
}

/// Default full schema JSON (all tools) as a static string for simple cases.
pub const tool_schemas_json_all = "[" ++ schema_read ++ "," ++ schema_write ++ "," ++ schema_edit ++ "," ++ schema_bash ++ "," ++ schema_grep ++ "," ++ schema_find ++ "," ++ schema_ls ++ "]";

pub fn execute(ctx: ToolContext, name: []const u8, arguments_json: []const u8) !ToolResult {
    if (std.mem.eql(u8, name, "read")) return executeRead(ctx, arguments_json);
    if (std.mem.eql(u8, name, "write")) return executeWrite(ctx, arguments_json);
    if (std.mem.eql(u8, name, "edit")) return executeEdit(ctx, arguments_json);
    if (std.mem.eql(u8, name, "bash")) return executeBash(ctx, arguments_json);
    if (std.mem.eql(u8, name, "grep")) return executeGrep(ctx, arguments_json);
    if (std.mem.eql(u8, name, "find")) return executeFind(ctx, arguments_json);
    if (std.mem.eql(u8, name, "ls")) return executeLs(ctx, arguments_json);
    return try errMsg(ctx.gpa, "unknown tool: {s}", .{name});
}

fn ownedResult(msg: []u8, is_error: bool) ToolResult {
    return .{ .content = msg, .is_error = is_error };
}

fn errMsg(gpa: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !ToolResult {
    return ownedResult(try std.fmt.allocPrint(gpa, fmt, args), true);
}

fn okMsg(gpa: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !ToolResult {
    return ownedResult(try std.fmt.allocPrint(gpa, fmt, args), false);
}

fn resolvePath(gpa: std.mem.Allocator, cwd: []const u8, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) return try gpa.dupe(u8, path);
    return try std.fs.path.join(gpa, &.{ cwd, path });
}

fn parseStringField(gpa: std.mem.Allocator, arguments_json: []const u8, field: []const u8) !?[]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, arguments_json, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const v = parsed.value.object.get(field) orelse return null;
    if (v != .string) return null;
    return try gpa.dupe(u8, v.string);
}

fn executeRead(ctx: ToolContext, arguments_json: []const u8) !ToolResult {
    const parsed = std.json.parseFromSlice(files.Read, ctx.gpa, arguments_json, .{}) catch |err| return errMsg(ctx.gpa, "read: invalid parameters ({s})", .{@errorName(err)});
    defer parsed.deinit();
    const req = parsed.value;
    if (req.path.len == 0) return errMsg(ctx.gpa, "read: missing path", .{});
    const full = try resolvePath(ctx.gpa, ctx.cwd, req.path);
    defer ctx.gpa.free(full);
    const data = files.read(ctx.gpa, ctx.io, full, req.offset, req.limit) catch |err| return errMsg(ctx.gpa, "read failed: {s}", .{@errorName(err)});
    return ownedResult(data, false);
}

fn executeWrite(ctx: ToolContext, arguments_json: []const u8) !ToolResult {
    const req = std.json.parseFromSlice(struct { path: []const u8, content: []const u8 }, ctx.gpa, arguments_json, .{}) catch |err| return errMsg(ctx.gpa, "write: invalid parameters ({s})", .{@errorName(err)});
    defer req.deinit();
    if (req.value.path.len == 0) return errMsg(ctx.gpa, "write: missing path", .{});
    const full = try resolvePath(ctx.gpa, ctx.cwd, req.value.path);
    defer ctx.gpa.free(full);
    files.write(ctx.io, full, req.value.content) catch |err| return errMsg(ctx.gpa, "write failed: {s}", .{@errorName(err)});
    return okMsg(ctx.gpa, "Wrote {d} bytes to {s}", .{ req.value.content.len, req.value.path });
}

fn executeEdit(ctx: ToolContext, arguments_json: []const u8) !ToolResult {
    const req = std.json.parseFromSlice(files.Request, ctx.gpa, arguments_json, .{}) catch |err| return errMsg(ctx.gpa, "edit: invalid parameters ({s})", .{@errorName(err)});
    defer req.deinit();
    if (req.value.path.len == 0) return errMsg(ctx.gpa, "edit: missing path", .{});
    const full = try resolvePath(ctx.gpa, ctx.cwd, req.value.path);
    defer ctx.gpa.free(full);
    var single: [1]files.Edit = undefined;
    const edits = req.value.changes(&single) catch |err| return errMsg(ctx.gpa, "edit: {s}", .{@errorName(err)});
    files.edit(ctx.gpa, ctx.io, full, edits) catch |err| return errMsg(ctx.gpa, "edit failed: {s}", .{@errorName(err)});
    return okMsg(ctx.gpa, "Edited {s} ({d} replacements)", .{ req.value.path, edits.len });
}

fn executeBash(ctx: ToolContext, arguments_json: []const u8) !ToolResult {
    const command = try parseStringField(ctx.gpa, arguments_json, "command") orelse
        return try errMsg(ctx.gpa, "bash: missing command", .{});
    defer ctx.gpa.free(command);

    const argv: []const []const u8 = if (builtin.os.tag == .windows)
        &[_][]const u8{ "cmd.exe", "/C", command }
    else
        &[_][]const u8{ "sh", "-c", command };

    const run_result = std.process.run(ctx.gpa, ctx.io, .{
        .argv = argv,
        .cwd = .{ .path = ctx.cwd },
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    }) catch |err| {
        return try errMsg(ctx.gpa, "bash spawn failed: {s}", .{@errorName(err)});
    };
    defer ctx.gpa.free(run_result.stdout);
    defer ctx.gpa.free(run_result.stderr);

    const code: i32 = switch (run_result.term) {
        .exited => |c| @intCast(c),
        .signal => -1,
        .stopped => -1,
        .unknown => |u| -@as(i32, @intCast(u)),
    };

    return ownedResult(try std.fmt.allocPrint(ctx.gpa, "exit={d}\nstdout:\n{s}\nstderr:\n{s}", .{
        code,
        run_result.stdout,
        run_result.stderr,
    }), code != 0);
}

pub const matchGlob = @import("pattern.zig").globMatch;

fn executeGrep(ctx: ToolContext, arguments_json: []const u8) !ToolResult {
    return executeSearch(ctx, arguments_json, false);
}

fn executeFind(ctx: ToolContext, arguments_json: []const u8) !ToolResult {
    return executeSearch(ctx, arguments_json, true);
}

fn executeSearch(ctx: ToolContext, arguments_json: []const u8, find: bool) !ToolResult {
    const parsed = std.json.parseFromSlice(search.Search, ctx.gpa, arguments_json, .{}) catch |err| return errMsg(ctx.gpa, "search: invalid parameters ({s})", .{@errorName(err)});
    defer parsed.deinit();
    const result = search.execute(ctx, parsed.value, find) catch |err| return errMsg(ctx.gpa, "search failed: {s}", .{@errorName(err)});
    return ownedResult(result, false);
}

fn executeLs(ctx: ToolContext, arguments_json: []const u8) !ToolResult {
    const parsed = std.json.parseFromSlice(struct { path: []const u8 = ".", limit: usize = 500 }, ctx.gpa, arguments_json, .{}) catch |err| return errMsg(ctx.gpa, "ls: invalid parameters ({s})", .{@errorName(err)});
    defer parsed.deinit();
    const limit = parsed.value.limit;
    if (limit == 0 or limit > 100_000) return errMsg(ctx.gpa, "ls: invalid limit", .{});
    const full = try resolvePath(ctx.gpa, ctx.cwd, parsed.value.path);
    defer ctx.gpa.free(full);

    var dir = std.Io.Dir.cwd().openDir(ctx.io, full, .{ .iterate = true }) catch |err| {
        return try errMsg(ctx.gpa, "ls failed: {s}", .{@errorName(err)});
    };
    defer dir.close(ctx.io);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(ctx.gpa);
    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next(ctx.io)) |entry| {
        if (count >= limit or out.items.len + entry.name.len + 3 > files.max_bytes) {
            try out.appendSlice(ctx.gpa, "... (limit reached)\n");
            break;
        }
        const kind_ch: u8 = switch (entry.kind) {
            .directory => 'd',
            .file => 'f',
            .sym_link => 'l',
            else => '?',
        };
        const line_out = try std.fmt.allocPrint(ctx.gpa, "{c} {s}\n", .{ kind_ch, entry.name });
        defer ctx.gpa.free(line_out);
        try out.appendSlice(ctx.gpa, line_out);
        count += 1;
    }
    if (out.items.len == 0) {
        return try okMsg(ctx.gpa, "(empty directory)", .{});
    }
    return ownedResult(try out.toOwnedSlice(ctx.gpa), false);
}

test "read write edit tools on temp fixture" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    const tmp_path = path_buf[0..n];

    const ctx = ToolContext{ .gpa = gpa, .io = io, .cwd = tmp_path };

    var w = try execute(ctx, "write",
        \\{"path":"hello.txt","content":"hello world"}
    );
    defer w.deinit(gpa);
    try std.testing.expect(!w.is_error);

    var r = try execute(ctx, "read",
        \\{"path":"hello.txt"}
    );
    defer r.deinit(gpa);
    try std.testing.expect(!r.is_error);
    try std.testing.expectEqualStrings("hello world", r.content);

    var e = try execute(ctx, "edit",
        \\{"path":"hello.txt","old_string":"world","new_string":"pi"}
    );
    defer e.deinit(gpa);
    try std.testing.expect(!e.is_error);

    var r2 = try execute(ctx, "read",
        \\{"path":"hello.txt"}
    );
    defer r2.deinit(gpa);
    try std.testing.expectEqualStrings("hello pi", r2.content);
}

test "bash tool echoes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    const tmp_path = path_buf[0..n];
    const ctx = ToolContext{ .gpa = gpa, .io = io, .cwd = tmp_path };

    var b = try execute(ctx, "bash",
        \\{"command":"echo pi-bash-ok"}
    );
    defer b.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, b.content, "pi-bash-ok") != null);
    try std.testing.expect(std.mem.indexOf(u8, b.content, "exit=0") != null);
}

test "grep find ls tools" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    const tmp_path = path_buf[0..n];
    const ctx = ToolContext{ .gpa = gpa, .io = io, .cwd = tmp_path };

    // setup files
    {
        var w1 = try execute(ctx, "write",
            \\{"path":"a.txt","content":"alpha unique-token beta"}
        );
        defer w1.deinit(gpa);
        var w2 = try execute(ctx, "write",
            \\{"path":"sub/b.md","content":"no match here"}
        );
        defer w2.deinit(gpa);
    }

    var g = try execute(ctx, "grep",
        \\{"pattern":"unique-token"}
    );
    defer g.deinit(gpa);
    try std.testing.expect(!g.is_error);
    try std.testing.expect(std.mem.indexOf(u8, g.content, "unique-token") != null);

    var f = try execute(ctx, "find",
        \\{"pattern":"*.txt"}
    );
    defer f.deinit(gpa);
    try std.testing.expect(!f.is_error);
    try std.testing.expect(std.mem.indexOf(u8, f.content, "a.txt") != null);

    var l = try execute(ctx, "ls",
        \\{"path":"."}
    );
    defer l.deinit(gpa);
    try std.testing.expect(!l.is_error);
    try std.testing.expect(std.mem.indexOf(u8, l.content, "a.txt") != null);
}

test "tool filter allowlist" {
    const gpa = std.testing.allocator;
    const filter = ToolFilter{ .allow = &[_][]const u8{ "read", "write" } };
    try std.testing.expect(filter.isEnabled("read"));
    try std.testing.expect(!filter.isEnabled("bash"));
    const json = try toolSchemasJson(gpa, filter);
    defer gpa.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"read\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"bash\"") == null);
}

test "matchGlob basics" {
    try std.testing.expect(matchGlob("*.txt", "a.txt"));
    try std.testing.expect(!matchGlob("*.txt", "a.md"));
    try std.testing.expect(matchGlob("**/*.md", "sub/b.md"));
    try std.testing.expect(matchGlob("sub/*", "sub/b.md"));
}

test "wildcard allow, deny and read-only guards agree with published schemas" {
    const filter = ToolFilter{
        .allow = &.{ "r*", "w*", "bash", "edit", "ls", "g*" },
        .exclude = &.{"gr*"},
        .read_only = true,
    };
    try std.testing.expect(filter.isEnabled("read"));
    try std.testing.expect(filter.isEnabled("ls"));
    for ([_][]const u8{ "grep", "bash", "write", "edit", "unknown" }) |name| {
        try std.testing.expect(!filter.isEnabled(name));
    }
    const gpa = std.testing.allocator;
    const all = try toolSchemasJson(gpa, .{});
    defer gpa.free(all);
    try std.testing.expectEqualStrings(tool_schemas_json_all, all);
    const names = try filter.enabledNames(gpa);
    defer gpa.free(names);
    try std.testing.expectEqual(@as(usize, 2), names.len);
}
