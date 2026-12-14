//! One isolated workspace and allowlisted environment per CLI case.
const std = @import("std");
const builtin = @import("builtin");
const proc = @import("process.zig");
const Io = std.Io;
pub const Json = std.json.Value;
const Allocator = std.mem.Allocator;
pub const Case = @This();

a: Allocator,
io: Io,
root: []const u8,
dir: Io.Dir,
binary: []const u8,
runner: []const u8,
env: std.process.Environ.Map,
serial: usize = 0,

pub fn create(
    allocator: Allocator,
    io: Io,
    suite_root: []const u8,
    binary: []const u8,
    runner: []const u8,
    parent: *const std.process.Environ.Map,
    directory: []const u8,
) !Case {
    const candidate = try std.fs.path.join(allocator, &.{ suite_root, directory });
    const cwd = Io.Dir.cwd();
    // createDir rather than createDirPath: never reuse a case or a symlink.
    try cwd.createDir(io, candidate, .default_dir);
    errdefer cwd.deleteTree(io, candidate) catch {};
    const root = try cwd.realPathFileAlloc(io, candidate, allocator);
    const dir = try cwd.openDir(io, root, .{ .iterate = true });
    errdefer dir.close(io);
    var env = std.process.Environ.Map.init(allocator);
    for ([_][]const u8{ "SYSTEMROOT", "WINDIR", "PATH", "PATHEXT", "COMSPEC", "LANG" }) |key| {
        if (parent.get(key)) |value| try env.put(key, value);
    }
    for ([_][]const u8{ "HOME", "USERPROFILE", "TMP", "TEMP", "TMPDIR" }) |key| try env.put(key, root);
    try env.put("PI_AGENT_DIR", try std.fs.path.join(allocator, &.{ root, "agent" }));
    try env.put("PI_SESSION_DIR", try std.fs.path.join(allocator, &.{ root, "sessions" }));
    var ctx: Case = .{ .a = allocator, .io = io, .root = root, .dir = dir, .binary = binary, .runner = runner, .env = env };
    try ctx.answers(&.{ "hello", "second", "third", "fourth" });
    return ctx;
}

pub fn deinit(ctx: *Case) !void {
    ctx.dir.close(ctx.io);
    ctx.env.deinit();
    try Io.Dir.cwd().deleteTree(ctx.io, ctx.root);
}

pub fn relative(name: []const u8) !void {
    if (name.len == 0 or std.fs.path.isAbsolute(name) or std.mem.indexOfScalar(u8, name, ':') != null)
        return error.CaseNeedsRelativePath;
    var parts = std.mem.splitAny(u8, name, "/\\");
    while (parts.next()) |part| {
        if (part.len == 0 or eql(part, ".") or eql(part, ".."))
            return error.CaseNeedsRelativePath;
    }
}

pub fn path(ctx: *const Case, name: []const u8) ![]const u8 {
    try relative(name);
    return std.fs.path.join(ctx.a, &.{ ctx.root, name });
}

pub fn makeDir(ctx: *const Case, name: []const u8) !void {
    try relative(name);
    try ctx.dir.createDirPath(ctx.io, name);
}

pub fn write(ctx: *const Case, name: []const u8, content: []const u8) !void {
    try relative(name);
    if (std.fs.path.dirname(name)) |parent| try ctx.dir.createDirPath(ctx.io, parent);
    return ctx.dir.writeFile(ctx.io, .{ .sub_path = name, .data = content });
}

const WinFileTime = extern struct { low: u32, high: u32 };
extern "kernel32" fn SetFileTime(
    file: std.os.windows.HANDLE,
    created: ?*const WinFileTime,
    accessed: ?*const WinFileTime,
    modified: ?*const WinFileTime,
) callconv(.winapi) i32;

/// Set exact timestamps only on owned regular fixture files. Zig 0.16's
/// Windows Dir.setTimestamps is not yet implemented.
pub fn setSeconds(ctx: *Case, name: []const u8, seconds: i64) !void {
    try relative(name);
    if (builtin.os.tag == .windows) {
        const file = try ctx.dir.openFile(ctx.io, name, .{ .mode = .read_write, .follow_symlinks = false, .allow_directory = false });
        defer file.close(ctx.io);
        if ((try file.stat(ctx.io)).kind != .file) return error.ExpectedFixtureFile;
        const ticks = std.math.cast(u64, (@as(i96, seconds) + 11_644_473_600) * 10_000_000) orelse return error.TimeOutOfRange;
        const timestamp: WinFileTime = .{ .low = @truncate(ticks), .high = @truncate(ticks >> 32) };
        if (SetFileTime(file.handle, null, &timestamp, &timestamp) == 0) return error.SetFixtureTimestampsFailed;
    } else {
        const t: Io.Timestamp = .{ .nanoseconds = @as(i96, seconds) * std.time.ns_per_s };
        try ctx.dir.setTimestamps(ctx.io, name, .{ .follow_symlinks = false, .modify_timestamp = .{ .new = t }, .access_timestamp = .{ .new = t } });
    }
}

pub fn read(ctx: *const Case, name: []const u8) ![]const u8 {
    try relative(name);
    return ctx.dir.readFileAlloc(ctx.io, name, ctx.a, .limited(8 * 1024 * 1024));
}

pub fn exists(ctx: *const Case, name: []const u8) !bool {
    try relative(name);
    ctx.dir.access(ctx.io, name, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

pub fn answers(ctx: *const Case, strings: []const []const u8) !void {
    const Item = struct { content: []const u8 };
    const rows = try ctx.a.alloc(Item, strings.len);
    for (rows, strings) |*item, content| item.* = .{ .content = content };
    try ctx.answersValue(rows);
}

pub fn answersValue(ctx: *const Case, script: anytype) !void {
    try ctx.write("answers.json", try std.json.Stringify.valueAlloc(ctx.a, script, .{}));
}

pub const Run = struct {
    input: []const u8 = "",
    success: bool = true,
    mock: bool = true,
    cwd: ?[]const u8 = null,
};

pub fn pi(ctx: *Case, argv: []const []const u8, opt: Run) !proc.Output {
    if (!opt.mock) try validateDirect(argv);
    var all: std.ArrayList([]const u8) = .empty;
    try all.append(ctx.a, ctx.binary);
    if (opt.mock) try all.appendSlice(ctx.a, &.{ "--offline", "--mock-script", try ctx.path("answers.json") });
    try all.appendSlice(ctx.a, argv);
    const file = blk: {
        if (opt.input.len == 0) break :blk null;
        const input_name = try std.fmt.allocPrint(ctx.a, "stdin-{d}.fixture", .{ctx.serial});
        ctx.serial += 1;
        try ctx.write(input_name, opt.input);
        break :blk try ctx.dir.openFile(ctx.io, input_name, .{});
    };
    defer if (file) |f| f.close(ctx.io);
    const result = try proc.collect(ctx.a, ctx.io, .{
        .cwd = if (opt.cwd) |path_suffix| try ctx.path(path_suffix) else ctx.root,
        .argv = all.items,
        .environ = &ctx.env,
        .stdin = if (file) |f| .{ .file = f } else .ignore,
    });
    if ((result.term == .exited and result.term.exited == 0) != opt.success or
        (opt.success and std.mem.indexOf(u8, result.stderr, "leaked") != null))
    {
        var out_buf: [4096]u8 = undefined;
        var err_buf: [4096]u8 = undefined;
        const stdout = escapeExcerpt(result.stdout[result.stdout.len -| 1024..], &out_buf);
        const stderr = escapeExcerpt(result.stderr[result.stderr.len -| 1024..], &err_buf);
        std.debug.print("unexpected child result {any}; stdout tail {s}; stderr tail {s}\n", .{ result.term, stdout, stderr });
        return error.UnexpectedCliResult;
    }
    return result;
}

/// Only deliberate fake keys and explicitly loopback transport fixtures are
/// accepted by the harness. Production credentials are never inherited.
pub fn validateDirect(argv: []const []const u8) !void {
    for (argv, 0..) |arg, i| {
        if (eql(arg, "--base-url")) {
            if (i + 1 == argv.len or !localBase(argv[i + 1])) return error.NonLoopbackFixture;
        } else if (std.mem.startsWith(u8, arg, "--base-url=")) {
            if (!localBase(arg["--base-url=".len..])) return error.NonLoopbackFixture;
        } else if (eql(arg, "--api-key")) {
            if (i + 1 == argv.len or !dummy(argv[i + 1])) return error.CredentialUnsafeForFixture;
        } else if (std.mem.startsWith(u8, arg, "--api-key=")) {
            if (!dummy(arg["--api-key=".len..])) return error.CredentialUnsafeForFixture;
        }
    }
}

fn dummy(key: []const u8) bool {
    for ([_][]const u8{ "dummy", "dummy-value-not-a-credential", "test-key", "test", "does-not-leak", "NOT-A-KEY" }) |known| {
        if (eql(known, key)) return true;
    }
    return false;
}

pub fn localBase(url: []const u8) bool {
    const port = "http://127.0.0.1:";
    if (!std.mem.startsWith(u8, url, port)) return false;
    const location = url[port.len..];
    const split = std.mem.indexOfScalar(u8, location, '/') orelse location.len;
    if (split == 0 or split > 5) return false;
    for (location[0..split]) |ch| if (!std.ascii.isDigit(ch)) return false;
    return (std.fmt.parseInt(u16, location[0..split], 10) catch return false) != 0;
}

pub fn parse(ctx: *const Case, raw: []const u8) !Json {
    return std.json.parseFromSliceLeaky(Json, ctx.a, raw, .{});
}

pub fn jsonLines(ctx: *const Case, bytes: []const u8) ![]const Json {
    var out: std.ArrayList(Json) = .empty;
    if (bytes.len == 0) return &.{};
    const lines_bytes = if (bytes[bytes.len - 1] == '\n') bytes[0 .. bytes.len - 1] else bytes;
    var lines = std.mem.splitScalar(u8, lines_bytes, '\n');
    while (lines.next()) |line| try out.append(ctx.a, try ctx.parse(line));
    return out.items;
}

pub fn jsonText(value: Json) ![]const u8 {
    if (value != .string) return error.ExpectedJsonString;
    return value.string;
}

pub fn field(value: Json, name: []const u8) !Json {
    if (value != .object) return error.ExpectedJsonObject;
    return value.object.get(name) orelse {
        std.debug.print("missing JSON field {s}\n", .{name});
        return error.MissingJsonField;
    };
}

pub fn at(value: Json, index: usize) !Json {
    if (value != .array) return error.ExpectedJsonArray;
    if (index >= value.array.items.len) return error.MissingJsonElement;
    return value.array.items[index];
}

pub fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn contains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) return;
    var key_buf: [1024]u8 = undefined;
    var tail: [4096]u8 = undefined;
    std.debug.print("missing {s}; output tail {s}\n", .{
        escapeExcerpt(needle, &key_buf), escapeExcerpt(haystack[haystack.len -| 1024..], &tail),
    });
    return error.ExpectedSubstring;
}

pub fn absent(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) return;
    var key_buf: [1024]u8 = undefined;
    std.debug.print("unexpectedly present {s}\n", .{escapeExcerpt(needle, &key_buf)});
    return error.UnwantedSubstring;
}

pub fn sessionFiles(ctx: *const Case) ![]const []const u8 {
    const sessions = ctx.dir.openDir(ctx.io, "sessions", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer sessions.close(ctx.io);
    var iter = sessions.iterate();
    var names: std.ArrayList([]const u8) = .empty;
    while (try iter.next(ctx.io)) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".jsonl"))
            try names.append(ctx.a, try std.fs.path.join(ctx.a, &.{ "sessions", entry.name }));
    }
    const Comparator = struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    };
    std.mem.sort([]const u8, names.items, {}, Comparator.lt);
    return names.items;
}

pub fn userMessages(ctx: *const Case, file: []const u8) ![]const []const u8 {
    const rows = try ctx.jsonLines(try ctx.read(file));
    var messages: std.ArrayList([]const u8) = .empty;
    for (rows) |row| {
        if (row != .object) continue;
        const role = row.object.get("role") orelse continue;
        if (role == .string and eql(role.string, "user"))
            try messages.append(ctx.a, try jsonText(try field(row, "content")));
    }
    return messages.items;
}

pub fn expectStringList(expected: []const []const u8, actual: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |e, a| try std.testing.expectEqualStrings(e, a);
}

pub fn expectUsers(ctx: *const Case, file: []const u8, expected: []const []const u8) !void {
    return expectStringList(expected, try ctx.userMessages(file));
}

pub fn expectLine(output: []const u8, expected: []const u8) !void {
    var lines = std.mem.tokenizeAny(u8, output, "\r\n");
    while (lines.next()) |line| if (eql(line, expected)) return;
    std.debug.print("missing line {s}\n", .{expected});
    return error.ExpectedLine;
}

pub fn rpc(ctx: *Case, input: []const u8, flags: []const []const u8) ![]const Json {
    const args = try std.mem.concat(ctx.a, []const u8, &.{ &.{ "--mode", "rpc" }, flags });
    return ctx.jsonLines((try ctx.pi(args, .{ .input = input })).stdout);
}

pub fn pick(ctx: *const Case, source: []const Json, key: []const u8, value: []const u8) ![]const Json {
    var rows: std.ArrayList(Json) = .empty;
    for (source) |row| {
        if (row != .object) continue;
        const tag = row.object.get(key) orelse continue;
        if (tag == .string and eql(tag.string, value)) try rows.append(ctx.a, row);
    }
    return rows.items;
}

pub fn data(row: Json) !Json {
    return field(row, "data");
}

pub fn text(row: Json, key: []const u8) ![]const u8 {
    return jsonText(try field(row, key));
}

pub fn number(row: Json, key: []const u8) !i64 {
    const value = try field(row, key);
    if (value != .integer) return error.ExpectedJsonInteger;
    return value.integer;
}

pub fn truth(row: Json, key: []const u8) !bool {
    const value = try field(row, key);
    if (value != .bool) return error.ExpectedJsonBool;
    return value.bool;
}

pub fn count(row: Json, key: []const u8) !usize {
    const value = try field(row, key);
    if (value != .array) return error.ExpectedJsonArray;
    return value.array.items.len;
}

pub fn jsonEqual(left: Json, right: Json) bool {
    if (std.meta.activeTag(left) != std.meta.activeTag(right)) return false;
    return switch (left) {
        .null => true,
        .bool => left.bool == right.bool,
        .integer => left.integer == right.integer,
        .float => left.float == right.float,
        .number_string => eql(left.number_string, right.number_string),
        .string => eql(left.string, right.string),
        .array => blk: {
            if (left.array.items.len != right.array.items.len) break :blk false;
            for (left.array.items, right.array.items) |a, b| if (!jsonEqual(a, b)) break :blk false;
            break :blk true;
        },
        .object => blk: {
            if (left.object.count() != right.object.count()) break :blk false;
            for (left.object.keys(), left.object.values()) |key, actual| {
                if (!jsonEqual(actual, right.object.get(key) orelse break :blk false)) break :blk false;
            }
            break :blk true;
        },
    };
}

pub fn expectJson(ctx: *const Case, expected: []const u8, actual: Json) !void {
    if (jsonEqual(try ctx.parse(expected), actual)) return;
    const got = try std.json.Stringify.valueAlloc(ctx.a, actual, .{});
    std.debug.print("expected JSON {s}; got {s}\n", .{ expected, got });
    return error.JsonMismatch;
}

/// Never emit a raw captured VT/OSC sequence to test logs.
pub fn escapeExcerpt(source: []const u8, dest: []u8) []const u8 {
    const hex = "0123456789abcdef";
    var len: usize = 0;
    for (source) |byte| {
        if (byte >= ' ' and byte <= '~' and byte != '\\') {
            if (len == dest.len) break;
            dest[len] = byte;
            len += 1;
        } else {
            if (dest.len - len < 4) break;
            dest[len..][0..4].* = .{ '\\', 'x', hex[byte >> 4], hex[byte & 15] };
            len += 4;
        }
    }
    return dest[0..len];
}
