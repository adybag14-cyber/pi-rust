//! Built-in coding tools: read, write, edit, bash, grep, find, ls.
const std = @import("std");
const Io = std.Io;
const builtin = @import("builtin");
const files = @import("files.zig");
const paths = @import("tool_path.zig");
const Lease = @import("mutations.zig").Lease;
const search = @import("search.zig");
const config = @import("../config.zig");

pub const EditDetails = files.EditDetails;
pub const ReadTruncation = files.Truncation;
pub const SearchDetails = search.Details;
pub const ToolResult = struct {
    details: ?EditDetails = null,
    truncation: ?ReadTruncation = null,
    search_details: ?SearchDetails = null,
    content: []u8,
    is_error: bool,
    exit_code: ?i64 = null,
    truncated: bool = false,

    pub fn deinit(self: *ToolResult, gpa: std.mem.Allocator) void {
        gpa.free(self.content);
        if (self.details) |details| details.deinit(gpa);
        self.* = undefined;
    }
};

/// Lifecycle of one admitted built-in file-read attempt, not a tool grant.
pub const ReadExecution = enum { started, finished };

pub const ReadExecutionObserver = struct {
    context: ?*anyopaque = null,
    receive: *const fn (?*anyopaque, ReadExecution) void,
};

pub const ReadPolicyDecision = enum { permit, deny };

/// Narrow an already admitted built-in read. No request data or authority
/// passes through the callback; a permit just keeps the old reader.
pub const ReadPolicy = struct {
    context: ?*anyopaque = null,
    decide: *const fn (?*anyopaque) ReadPolicyDecision,
};

pub const ToolContext = struct {
    gpa: std.mem.Allocator,
    io: Io,
    cwd: []const u8,
    /// A caller-owned source map; null never inherits the parent environment for shell execution.
    shell_env: ?*const std.process.Environ.Map = null,
    /// Optional tilde expansion for file tools. The SDK never consults the process environment.
    tool_home: ?[]const u8 = null,
    /// Share one queue across cooperating concurrent file-tool callers.
    mutation_queue: ?*@import("mutations.zig").Queue = null,
    /// Only a trusted host may opt in. Tool JSON cannot grant this behavior.
    fuzzy_edits: bool = false,
    read_execution: ?ReadExecutionObserver = null,
    read_policy: ?ReadPolicy = null,
};

/// Defense in depth only: a shell running as the current user is not a sandbox.
pub fn shellEnvironment(gpa: std.mem.Allocator, source: *const std.process.Environ.Map) !std.process.Environ.Map {
    var map = try source.clone(gpa);
    errdefer map.deinit();
    // These are process markers, not permissions. The caller's originals stay
    // intact; the SDK never creates a child environment implicitly.
    try map.put("AI_AGENT", "pi");
    try map.put("PI_CODING_AGENT", "true");
    // The terminal's resume token belongs to the parent, never its tools.
    _ = map.swapRemove("OSC7577_TOKEN");
    // The native tool uses cmd.exe on Windows. If a command invokes pwsh,
    // mirror Pi's child-only default without changing the parent environment.
    const telemetry = "POWERSHELL_TELEMETRY_OPTOUT";
    if (builtin.os.tag == .windows and map.get(telemetry) == null) try map.put(telemetry, "1");
    for ([_][]const u8{
        config.ENV_API_KEY,
        config.ENV_OPENAI_KEY,
        config.ENV_ANTHROPIC_KEY,
        config.ENV_GOOGLE_KEY,
        config.ENV_GEMINI_KEY,
        config.ENV_DEEPSEEK_KEY,
        config.ENV_CEREBRAS_KEY,
        config.ENV_NVIDIA_KEY,
        config.ENV_OPENROUTER_KEY,
        config.ENV_XAI_KEY,
        config.ENV_HF_TOKEN,
        config.ENV_FIREWORKS_KEY,
        config.ENV_TOGETHER_KEY,
        config.ENV_AI_GATEWAY_KEY,
        config.ENV_OPENCODE_KEY,
        config.ENV_XIAOMI_KEY,
        config.ENV_BASETEN_KEY,
        config.ENV_MINIMAX_KEY,
        config.ENV_ANT_LING_KEY,
    }) |name| _ = map.swapRemove(name);
    return map;
}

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
    \\{"type":"function","function":{"name":"bash","description":"Run a shell command and return stdout, stderr, and exit code.","parameters":{"type":"object","properties":{"command":{"type":"string"},"timeout":{"type":"number","description":"Optional command output timeout in seconds (positive, at most 2147483.647)."}},"required":["command"]}}}
;
const schema_grep =
    \\{"type":"function","function":{"name":"grep","description":"Search source lines using a bounded regex subset (classes, anchors, groups, |, +, ?, *, {n}, {n,m}, {n,}) or literal text. Up to 32 context lines either side.","parameters":{"type":"object","properties":{"pattern":{"type":"string"},"path":{"type":"string"},"glob":{"type":"string"},"ignoreCase":{"type":"boolean"},"literal":{"type":"boolean"},"context":{"type":"integer","minimum":0,"maximum":32},"limit":{"type":"integer","minimum":1}},"required":["pattern"]}}}
;
const schema_find =
    \\{"type":"function","function":{"name":"find","description":"Find by basename at any depth or a path relative to the search directory, e.g. src/**/*.{ts,tsx}. Lowercase patterns ignore ASCII case.","parameters":{"type":"object","properties":{"pattern":{"type":"string"},"path":{"type":"string"},"limit":{"type":"integer","minimum":1,"maximum":100000}},"required":["pattern"]}}}
;
const schema_ls =
    \\{"type":"function","function":{"name":"ls","description":"List directory entries.","parameters":{"type":"object","properties":{"path":{"type":"string"},"limit":{"type":"integer","minimum":1,"maximum":100000}},"required":[]}}}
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

fn executeRead(ctx: ToolContext, arguments_json: []const u8) !ToolResult {
    const parsed = std.json.parseFromSlice(files.Read, ctx.gpa, arguments_json, .{}) catch |err| return errMsg(ctx.gpa, "read: invalid parameters ({s})", .{@errorName(err)});
    defer parsed.deinit();
    const req = parsed.value;
    if (req.path.len == 0 or std.mem.indexOfScalar(u8, req.path, 0) != null) return errMsg(ctx.gpa, "read: missing path", .{});
    var temp = std.heap.ArenaAllocator.init(ctx.gpa);
    defer temp.deinit();
    const located = paths.existing(temp.allocator(), ctx.io, ctx.cwd, ctx.tool_home, req.path) catch |err| return errMsg(ctx.gpa, "read failed: {s}", .{@errorName(err)});
    const full = located.full;
    var total: usize = 0;
    const data = readWithObserver(ctx, full, req, &total) catch |err| switch (err) {
        error.OffsetBeyondEndOfFile => return errMsg(ctx.gpa, "read failed: Offset {d} is beyond end of file ({d} lines total)", .{ req.offset, total }),
        error.FileNotFound => return errMsg(ctx.gpa, "read failed: FileNotFound (ENOENT)", .{}),
        error.ReadDeniedByHostPolicy => return errMsg(ctx.gpa, "read denied by host policy", .{}),
        else => return errMsg(ctx.gpa, "read failed: {s}", .{@errorName(err)}),
    };
    return .{
        .content = data.content,
        .is_error = false,
        .truncated = data.truncation != null,
        .truncation = data.truncation,
    };
}

fn readWithObserver(ctx: ToolContext, full: []const u8, req: files.Read, total: *usize) !@import("read_window.zig").Result {
    // Match the reader's argument guard before publishing an execution mark.
    // A valid attempt may still fail in the reader; neither mark reports why.
    if (req.offset == 0 or req.limit == 0) return error.ExpectedPositiveLineNumber;
    if (ctx.read_policy) |policy| {
        if (policy.decide(policy.context) == .deny) return error.ReadDeniedByHostPolicy;
    }
    if (ctx.read_execution) |observer| observer.receive(observer.context, .started);
    defer if (ctx.read_execution) |observer| observer.receive(observer.context, .finished);
    return files.readReportingEof(ctx.gpa, ctx.io, full, req.offset, req.limit, total);
}

fn executeWrite(ctx: ToolContext, arguments_json: []const u8) !ToolResult {
    const req = std.json.parseFromSlice(struct { path: []const u8, content: []const u8 }, ctx.gpa, arguments_json, .{}) catch |err| return errMsg(ctx.gpa, "write: invalid parameters ({s})", .{@errorName(err)});
    defer req.deinit();
    if (req.value.path.len == 0 or std.mem.indexOfScalar(u8, req.value.path, 0) != null) return errMsg(ctx.gpa, "write: missing path", .{});
    var temp = std.heap.ArenaAllocator.init(ctx.gpa);
    defer temp.deinit();
    const located = paths.destination(temp.allocator(), ctx.cwd, ctx.tool_home, req.value.path) catch |err| return errMsg(ctx.gpa, "write failed: {s}", .{@errorName(err)});
    const full = located.full;
    var lease = Lease{};
    try lease.acquire(ctx.mutation_queue, temp.allocator(), &.{located});
    defer lease.release();
    var result = try okMsg(ctx.gpa, "Wrote {d} bytes to {s}", .{ req.value.content.len, req.value.path });
    files.write(ctx.io, full, req.value.content) catch |err| {
        result.deinit(ctx.gpa);
        return errMsg(ctx.gpa, "write failed: {s}", .{@errorName(err)});
    };
    return result;
}

fn executeEdit(ctx: ToolContext, arguments_json: []const u8) !ToolResult {
    const req = std.json.parseFromSlice(files.Request, ctx.gpa, arguments_json, .{}) catch |err| return errMsg(ctx.gpa, "edit: invalid parameters ({s})", .{@errorName(err)});
    defer req.deinit();
    if (req.value.path.len == 0 or std.mem.indexOfScalar(u8, req.value.path, 0) != null) return errMsg(ctx.gpa, "edit: missing path", .{});
    var temp = std.heap.ArenaAllocator.init(ctx.gpa);
    defer temp.deinit();
    var single: [1]files.Edit = undefined;
    const edits = req.value.changes(&single) catch |err| return errMsg(ctx.gpa, "edit: {s}", .{@errorName(err)});
    const options = paths.candidates(temp.allocator(), ctx.cwd, ctx.tool_home, req.value.path) catch |err| return errMsg(ctx.gpa, "edit failed: {s}", .{@errorName(err)});
    var lease = Lease{};
    try lease.acquire(ctx.mutation_queue, temp.allocator(), options);
    defer lease.release();
    const located = paths.select(ctx.io, options) catch |err| return errMsg(ctx.gpa, "edit failed: {s}", .{@errorName(err)});
    const full = located.full;
    // Allocate both the receipt and the preview before committing the file.
    const note: []const u8 = if (ctx.fuzzy_edits) "; compatible matching enabled" else "";
    var result = try okMsg(ctx.gpa, "Edited {s} ({d} replacements{s})", .{ located.spelling, edits.len, note });
    result.details = files.editWith(ctx.gpa, ctx.io, full, edits, ctx.fuzzy_edits) catch |err| {
        result.deinit(ctx.gpa);
        return errMsg(ctx.gpa, "edit failed: {s}", .{@errorName(err)});
    };
    return result;
}

const BashRequest = struct {
    command: []const u8,
    timeout: ?f64 = null,

    fn deadline(req: BashRequest, io: Io) !Io.Timeout {
        const seconds = req.timeout orelse return .none;
        if (!std.math.isFinite(seconds) or seconds <= 0 or seconds > 2_147_483.647) return error.InvalidTimeout;
        const ms: i64 = @intFromFloat(@ceil(seconds * 1000));
        const duration: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(ms) } };
        return duration.toDeadline(io);
    }
};

fn tail(raw: []const u8, bytes: usize, lines: usize) []const u8 {
    var start = raw.len -| bytes;
    while (start < raw.len and raw[start] & 0xc0 == 0x80) start += 1;
    var remaining = lines;
    var i = raw.len;
    if (i > start and raw[i - 1] == '\n') i -= 1;
    while (i > start) {
        i -= 1;
        if (raw[i] == '\n') {
            remaining -= 1;
            if (remaining == 0) return raw[i + 1 ..];
        }
    }
    return raw[start..];
}

fn shellOutput(gpa: std.mem.Allocator, code: i64, stdout: []const u8, stderr: []const u8) !ToolResult {
    const binary_out = std.mem.indexOfScalar(u8, stdout, 0) != null or !std.unicode.utf8ValidateSlice(stdout);
    const binary_err = std.mem.indexOfScalar(u8, stderr, 0) != null or !std.unicode.utf8ValidateSlice(stderr);
    const omitted = "[non-UTF8 or binary stream omitted]";
    const out = if (binary_out) omitted else stdout;
    const err = if (binary_err) omitted else stderr;
    // Keep room for labels and truncation markers. Prefer recent diagnostics.
    const total_bytes: usize = files.max_bytes - 256;
    const trimmed_out = tail(out, total_bytes - @min(err.len, total_bytes / 2), if (err.len > 0) 990 else 1980);
    const trimmed_err = tail(err, total_bytes - trimmed_out.len, if (out.len > 0) 990 else 1980);
    var result = ownedResult(try std.fmt.allocPrint(gpa, "exit={d}\nstdout:\n{s}{s}\nstderr:\n{s}{s}", .{
        code,
        if (out.len != trimmed_out.len) "[stdout truncated; showing tail]\n" else "",
        trimmed_out,
        if (err.len != trimmed_err.len) "[stderr truncated; showing tail]\n" else "",
        trimmed_err,
    }), code != 0);
    result.exit_code = code;
    result.truncated = binary_out or binary_err or out.len != trimmed_out.len or err.len != trimmed_err.len;
    return result;
}

const WindowsShell = struct {
    extern "kernel32" fn GetSystemDirectoryW(buf: [*]u16, len: u32) callconv(.winapi) u32;

    /// Resolve directly from the OS, not the project, PATH, COMSPEC, where.exe
    /// or another child process. Do not fall back to an ambiguous bare name.
    fn path(a: std.mem.Allocator) ![]u8 {
        var wide: [1024]u16 = undefined;
        const n = GetSystemDirectoryW(&wide, wide.len);
        if (n == 0 or n >= wide.len) return error.SystemDirectoryUnavailable;
        const dir = try std.unicode.utf16LeToUtf8Alloc(a, wide[0..n]);
        defer a.free(dir);
        if (!std.fs.path.isAbsolute(dir)) return error.SystemDirectoryUnavailable;
        return std.fs.path.join(a, &.{ dir, "cmd.exe" });
    }
};

test "Windows interpreter is absolute and resolved directly from the OS" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const exe = try WindowsShell.path(std.testing.allocator);
    defer std.testing.allocator.free(exe);
    try std.testing.expect(std.fs.path.isAbsolute(exe));
    try std.testing.expectEqualStrings("cmd.exe", std.fs.path.basename(exe));
    const stat = try Io.Dir.cwd().statFile(std.testing.io, exe, .{});
    try std.testing.expectEqual(.file, stat.kind);
}

fn executeBash(ctx: ToolContext, arguments_json: []const u8) !ToolResult {
    const supplied_env = ctx.shell_env orelse return errMsg(ctx.gpa, "bash: explicit child environment required", .{});
    const req = std.json.parseFromSlice(BashRequest, ctx.gpa, arguments_json, .{}) catch |err| return errMsg(ctx.gpa, "bash: invalid parameters ({s})", .{@errorName(err)});
    defer req.deinit();
    const command = req.value.command;
    if (std.mem.trim(u8, command, " \t\n\r").len == 0 or std.mem.indexOfScalar(u8, command, 0) != null)
        return errMsg(ctx.gpa, "bash: invalid command", .{});
    const timeout = req.value.deadline(ctx.io) catch return errMsg(ctx.gpa, "bash: invalid timeout", .{});

    // Even a low-level library caller must pass this execution boundary.
    // Keep the source map untouched, and do not rely on CLI prefiltering.
    var child_env = try shellEnvironment(ctx.gpa, supplied_env);
    defer child_env.deinit();
    const interpreter: ?[]u8 = if (builtin.os.tag == .windows) WindowsShell.path(ctx.gpa) catch |err|
        return errMsg(ctx.gpa, "bash: system shell unavailable ({s})", .{@errorName(err)}) else null;
    defer if (interpreter) |exe| ctx.gpa.free(exe);
    const argv: []const []const u8 = if (interpreter) |exe|
        &[_][]const u8{ exe, "/D", "/C", command }
    else
        &[_][]const u8{ "sh", "-c", command };

    const run_result = std.process.run(ctx.gpa, ctx.io, .{
        .argv = argv,
        .cwd = .{ .path = ctx.cwd },
        .environ_map = &child_env,
        .create_no_window = true,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
        .timeout = timeout,
    }) catch |err| switch (err) {
        error.Timeout => return errMsg(ctx.gpa, "bash: output timeout after {d} seconds", .{req.value.timeout orelse 0}),
        error.StreamTooLong => return errMsg(ctx.gpa, "bash: output exceeded the 1 MiB per-stream capture limit", .{}),
        else => return errMsg(ctx.gpa, "bash failed: {s}", .{@errorName(err)}),
    };
    defer ctx.gpa.free(run_result.stdout);
    defer ctx.gpa.free(run_result.stderr);

    const code: i64 = switch (run_result.term) {
        .exited => |c| @intCast(c),
        .signal, .stopped => -1,
        .unknown => |u| -@as(i64, @max(1, u)),
    };
    return shellOutput(ctx.gpa, code, run_result.stdout, run_result.stderr);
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
    var report: ?SearchDetails = null;
    const result = search.executeDetailed(ctx, parsed.value, find, &report) catch |err| return errMsg(ctx.gpa, "search failed: {s}", .{@errorName(err)});
    return .{ .content = result, .is_error = false, .search_details = report };
}

fn executeLs(ctx: ToolContext, arguments_json: []const u8) !ToolResult {
    const parsed = std.json.parseFromSlice(struct { path: []const u8 = ".", limit: usize = 500 }, ctx.gpa, arguments_json, .{}) catch |err| return errMsg(ctx.gpa, "ls: invalid parameters ({s})", .{@errorName(err)});
    defer parsed.deinit();
    const limit = parsed.value.limit;
    if (std.mem.indexOfScalar(u8, parsed.value.path, 0) != null) return errMsg(ctx.gpa, "ls: invalid path", .{});
    if (limit == 0 or limit > 100_000) return errMsg(ctx.gpa, "ls: invalid limit", .{});
    var temp = std.heap.ArenaAllocator.init(ctx.gpa);
    defer temp.deinit();
    const located = paths.existing(temp.allocator(), ctx.io, ctx.cwd, ctx.tool_home, parsed.value.path) catch |err| return errMsg(ctx.gpa, "ls failed: {s}", .{@errorName(err)});
    const full = located.full;

    var dir = std.Io.Dir.cwd().openDir(ctx.io, full, .{ .iterate = true }) catch |err| {
        return try errMsg(ctx.gpa, "ls failed: {s}", .{@errorName(err)});
    };
    defer dir.close(ctx.io);

    const Row = struct {
        kind: u8,
        name: []const u8,

        fn lessThan(_: void, a: @This(), b: @This()) bool {
            return switch (std.ascii.orderIgnoreCase(a.name, b.name)) {
                .eq => std.mem.lessThan(u8, a.name, b.name),
                .lt => true,
                .gt => false,
            };
        }
    };
    var rows: std.ArrayList(Row) = .empty;
    defer {
        for (rows.items) |row| ctx.gpa.free(row.name);
        rows.deinit(ctx.gpa);
    }
    var names: usize = 0;
    var it = dir.iterate();
    var skipped = false;
    while (it.next(ctx.io) catch |err| return errMsg(ctx.gpa, "ls failed: {s}", .{@errorName(err)})) |entry| {
        names += entry.name.len;
        if (rows.items.len >= 100_000 or names > 8 * 1024 * 1024) return errMsg(ctx.gpa, "ls: directory too large to sort safely", .{});
        if (!std.unicode.utf8ValidateSlice(entry.name) or std.mem.indexOfAny(u8, entry.name, "\r\n") != null) {
            skipped = true;
            continue;
        }
        const kind: u8 = switch (entry.kind) {
            .directory => 'd',
            .file => 'f',
            .sym_link => 'l',
            else => '?',
        };
        try rows.ensureUnusedCapacity(ctx.gpa, 1);
        rows.appendAssumeCapacity(.{ .kind = kind, .name = try ctx.gpa.dupe(u8, entry.name) });
    }
    std.mem.sort(Row, rows.items, {}, Row.lessThan);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(ctx.gpa);
    var report: ?SearchDetails = null;
    for (rows.items, 0..) |row, i| {
        if (i >= limit or out.items.len + row.name.len + 128 > files.max_bytes) {
            report = .{
                .entryLimitReached = if (rows.items.len > limit) limit else null,
                .byteLimitReached = if (i < limit) files.max_bytes else null,
            };
            try out.appendSlice(ctx.gpa, "... (limit reached)\n");
            break;
        }
        try out.appendSlice(ctx.gpa, &.{ row.kind, ' ' });
        try out.appendSlice(ctx.gpa, row.name);
        try out.append(ctx.gpa, '\n');
    }
    if (skipped) try out.appendSlice(ctx.gpa, "[non-UTF8 or multiline names skipped]\n");
    if (out.items.len == 0) return okMsg(ctx.gpa, "(empty directory)", .{});
    return .{ .content = try out.toOwnedSlice(ctx.gpa), .is_error = false, .search_details = report };
}

test "output tails keep recent complete Unicode and exclude binary bytes" {
    const gpa = std.testing.allocator;
    try std.testing.expectEqualStrings("b\nc\n", tail("a\nb\nc\n", 50, 2));
    try std.testing.expectEqualStrings("c", tail("a\nb\nc", 50, 1));
    try std.testing.expectEqualStrings("!", tail("🐣!", 4, 2));
    var result = try shellOutput(gpa, 1, "data\n" ** 2000 ++ "completed", "\xff\x00");
    defer result.deinit(gpa);
    try std.testing.expect(result.is_error);
    try std.testing.expect(std.mem.indexOf(u8, result.content, "truncated") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.content, "completed") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.content, "omitted") != null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(result.content));
}

test "do not inherit Pi credential variables in CLI shell tools" {
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", "fixture");
    try env.put("PI_API_KEY", "dummy");
    try env.put("GEMINI_API_KEY", "dummy");
    try env.put(config.ENV_DEEPSEEK_KEY, "dummy");
    try env.put(config.ENV_CEREBRAS_KEY, "dummy");
    try env.put(config.ENV_NVIDIA_KEY, "dummy");
    try env.put(config.ENV_OPENROUTER_KEY, "dummy");
    try env.put(config.ENV_XAI_KEY, "dummy");
    try env.put(config.ENV_HF_TOKEN, "dummy");
    try env.put(config.ENV_FIREWORKS_KEY, "dummy");
    try env.put(config.ENV_TOGETHER_KEY, "dummy");
    try env.put(config.ENV_AI_GATEWAY_KEY, "dummy");
    try env.put(config.ENV_OPENCODE_KEY, "dummy");
    try env.put(config.ENV_XIAOMI_KEY, "dummy");
    try env.put(config.ENV_BASETEN_KEY, "dummy");
    try env.put(config.ENV_MINIMAX_KEY, "dummy");
    try env.put(config.ENV_ANT_LING_KEY, "fixture-ant-ling-marker");
    var filtered = try shellEnvironment(gpa, &env);
    defer filtered.deinit();
    try std.testing.expectEqualStrings("fixture", filtered.get("PATH").?);
    try std.testing.expect(filtered.get("GEMINI_API_KEY") == null and filtered.get("PI_API_KEY") == null);
    try std.testing.expect(env.get("PI_API_KEY") != null);
    for ([_][]const u8{ config.ENV_DEEPSEEK_KEY, config.ENV_CEREBRAS_KEY, config.ENV_NVIDIA_KEY, config.ENV_OPENROUTER_KEY, config.ENV_XAI_KEY, config.ENV_HF_TOKEN, config.ENV_FIREWORKS_KEY, config.ENV_TOGETHER_KEY, config.ENV_AI_GATEWAY_KEY, config.ENV_OPENCODE_KEY, config.ENV_XIAOMI_KEY, config.ENV_BASETEN_KEY, config.ENV_MINIMAX_KEY, config.ENV_ANT_LING_KEY }) |key| {
        try std.testing.expect(filtered.get(key) == null and env.get(key) != null);
    }
}

test "child process markers replace stale values without propagating the terminal resume token" {
    const t = std.testing;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("AI_AGENT", "parent");
    try env.put("PI_CODING_AGENT", "false");
    try env.put("OSC7577_TOKEN", "fixture-only");
    var child = try shellEnvironment(t.allocator, &env);
    defer child.deinit();
    try t.expectEqualStrings("pi", child.get("AI_AGENT").?);
    try t.expectEqualStrings("true", child.get("PI_CODING_AGENT").?);
    try t.expect(child.get("OSC7577_TOKEN") == null);
    try t.expectEqualStrings("parent", env.get("AI_AGENT").?);
    try t.expectEqualStrings("false", env.get("PI_CODING_AGENT").?);
    try t.expectEqualStrings("fixture-only", env.get("OSC7577_TOKEN").?);
}

test "PowerShell telemetry stays a Windows child default, preserving explicit choices" {
    const a = std.testing.allocator;
    const key = "POWERSHELL_TELEMETRY_OPTOUT";
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var child = try shellEnvironment(a, &env);
    defer child.deinit();
    if (builtin.os.tag == .windows) {
        try std.testing.expectEqualStrings("1", child.get(key).?);
    } else try std.testing.expect(child.get(key) == null);
    try std.testing.expect(env.get(key) == null);
    for ([_][]const u8{ "", "0", "false", "1" }) |choice| {
        try env.put(key, choice);
        var explicit = try shellEnvironment(a, &env);
        defer explicit.deinit();
        try std.testing.expectEqualStrings(choice, explicit.get(key).?);
        try std.testing.expectEqualStrings(choice, env.get(key).?);
    }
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

test "shell tool refuses an absent explicit child environment before I/O" {
    const a = std.testing.allocator;
    var denied = try execute(.{ .gpa = a, .io = Io.failing, .cwd = "." }, "bash",
        \\{"command":"fixture only","timeout":1}
    );
    defer denied.deinit(a);
    try std.testing.expect(denied.is_error and denied.exit_code == null);
    try std.testing.expectEqualStrings("bash: explicit child environment required", denied.content);
}

test "bash tool echoes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    const tmp_path = path_buf[0..n];
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    if (builtin.os.tag == .windows) {
        const interpreter = try WindowsShell.path(gpa);
        defer gpa.free(interpreter);
        const system_dir = std.fs.path.dirname(interpreter) orelse return error.SystemDirectoryUnavailable;
        const windows_dir = std.fs.path.dirname(system_dir) orelse return error.SystemDirectoryUnavailable;
        try env.put("SystemRoot", windows_dir);
    } else try env.put("PATH", "/usr/bin:/bin");
    try env.put("PI_FIXTURE_ECHO_CONTROL", "fixture-presence-only");
    try env.put("OSC7577_TOKEN", "fixture-presence-only");
    const ctx = ToolContext{ .gpa = gpa, .io = io, .cwd = tmp_path, .shell_env = &env };

    // Test presence in the admitted child without expanding either value.
    const request: []const u8 = if (builtin.os.tag == .windows)
        \\{"command":"if defined PI_FIXTURE_ECHO_CONTROL if not defined OSC7577_TOKEN echo pi-bash-ok"}
    else
        \\{"command":"if [ \"${PI_FIXTURE_ECHO_CONTROL+x}\" = x ] && [ \"${OSC7577_TOKEN+x}\" != x ]; then echo pi-bash-ok; fi"}
    ;
    var b = try execute(ctx, "bash", request);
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

test "explicit queue releases after a failed edit, a successful variant and a literal write" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = path_buf[0..try tmp.dir.realPath(t.io, &path_buf)];
    var queue = @import("mutations.zig").Queue{ .io = t.io };
    const ctx = ToolContext{ .gpa = t.allocator, .io = t.io, .cwd = cwd, .mutation_queue = &queue };
    try tmp.dir.writeFile(t.io, .{ .sub_path = "10\u{202f}AM.txt", .data = "start" });
    var bad = try execute(ctx, "edit",
        \\{"path":"10 AM.txt","oldText":"not present","newText":"wrong"}
    );
    defer bad.deinit(t.allocator);
    try t.expect(bad.is_error);
    try t.expectEqual(0, queue.count);
    var edit = try execute(ctx, "edit",
        \\{"path":"10 AM.txt","oldText":"start","newText":"edited"}
    );
    defer edit.deinit(t.allocator);
    try t.expect(!edit.is_error);
    try t.expectEqual(0, queue.count);
    var written = try execute(ctx, "write",
        \\{"path":"10 AM.txt","content":"created"}
    );
    defer written.deinit(t.allocator);
    try t.expect(!written.is_error);
    try t.expectEqual(0, queue.count);
    for ([_][2][]const u8{ .{ "10\u{202f}AM.txt", "edited" }, .{ "10 AM.txt", "created" } }) |pair| {
        const bytes = try tmp.dir.readFileAlloc(t.io, pair[0], t.allocator, .limited(32));
        defer t.allocator.free(bytes);
        try t.expectEqualStrings(pair[1], bytes);
    }
}

test "a queued edit resolves the filename after a preceding writer creates a literal match" {
    const t = std.testing;
    const io = t.io;
    const alternate = "10\u{202f}AM.txt";
    const literal = "10 AM.txt";
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = buf[0..try tmp.dir.realPath(io, &buf)];
    try tmp.dir.writeFile(io, .{ .sub_path = alternate, .data = "unrelated" });

    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var q = @import("mutations.zig").Queue{ .io = io };
    var held = Lease{};
    try held.acquire(&q, a, &.{try paths.destination(a, cwd, null, literal)});
    defer held.release();
    const Worker = struct {
        fn edit(ctx: ToolContext) !void {
            var result = try execute(ctx, "edit",
                \\{"path":"10 AM.txt","oldText":"created","newText":"edited"}
            );
            defer result.deinit(ctx.gpa);
            if (result.is_error) return error.FailedEdit;
        }
    };
    const ctx = ToolContext{ .gpa = t.allocator, .io = io, .cwd = cwd, .mutation_queue = &q };
    var pending = try io.concurrent(Worker.edit, .{ctx});
    var joined = false;
    defer if (!joined) {
        pending.cancel(io) catch {};
    };
    // Synchronize on actual queue registration, not a presumed thread order.
    // A missing reservation is a bounded failure rather than an infinite wait.
    for (0..500) |_| {
        try q.mutex.lock(io);
        const registered = q.count == 2;
        q.mutex.unlock(io);
        if (registered) break;
        try io.sleep(.fromMilliseconds(4), .awake);
    } else return error.MissingReservation;
    try tmp.dir.writeFile(io, .{ .sub_path = literal, .data = "created" });
    held.release();
    joined = true;
    try pending.await(io);
    try t.expectEqual(0, q.count);
    const exact = try tmp.dir.readFileAlloc(io, literal, t.allocator, .limited(32));
    defer t.allocator.free(exact);
    try t.expectEqualStrings("edited", exact);
    const variant = try tmp.dir.readFileAlloc(io, alternate, t.allocator, .limited(32));
    defer t.allocator.free(variant);
    try t.expectEqualStrings("unrelated", variant);
}
