//! Explicit, read-only MCP diagnostics: optional bounded resource counts and
//! tool exposure, an opaque resource inventory, or one bounded local text
//! resource. No subprocesses, model tools, external hosts, redirects or
//! credential expansion.
//! Streamable HTTP subset: https://modelcontextprotocol.io/specification/2025-11-25/basic/transports
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const wire = @import("../ai/wire.zig");
const render = @import("../tui/render.zig");

const max_bytes = 256 * 1024;
const max_tools = 256;
const max_exposure_rules = 128;
const max_resources = 256;
const max_resource_read_uri = 256;
const max_resource_read_text = 64 * 1024;
const max_pages = 8;
const protocol = "2025-11-25";
const Kind = enum { stdio, http, loopback, override };
const Server = struct { name: []const u8, enabled: bool, kind: Kind, port: ?u16 = null };
const Probe = struct { name: []const u8, port: u16, protocolVersion: []const u8, tools: []const []const u8 };
const ResourceSummary = struct { advertised: bool = false, count: usize = 0, pages: usize = 0 };

const ExposureMode = enum { codemode, deferred, direct, hidden };
const ExposureRule = struct { pattern: []const u8, mode: ExposureMode, wildcard: bool };
const ExposureRow = struct { name: []const u8, mode: ExposureMode };
const ExposureSelection = struct { name: []const u8, port: u16, configuration: ?Value = null };

const ExposurePolicy = struct {
    inherited: ExposureMode = .codemode,
    rules: []const ExposureRule = &.{},

    fn modeFor(self: ExposurePolicy, name: []const u8) ExposureMode {
        for (self.rules) |rule| {
            if (!rule.wildcard and eq(rule.pattern, name)) return rule.mode;
        }
        for (self.rules) |rule| {
            if (rule.wildcard and matchesExposurePattern(rule.pattern, name)) return rule.mode;
        }
        return self.inherited;
    }
};

/// Literal, explicitly admitted SDK loopback target. Config bytes are inert;
/// no config file, environment, permission or credentials are consulted.
pub const ResourceTemplateProbe = struct {
    configuration: []const u8,
    name: []const u8,
    port: u16,
};

/// Cardinality only. No names, values, template expressions or cursor text.
pub const ResourceTemplateSummary = struct {
    advertised: bool = false,
    count: usize = 0,
    pages: usize = 0,
};
const Inventory = struct { tools: []const []const u8, resourceSummary: ?ResourceSummary = null };
const ProbeResult = struct { report: Probe, resourceSummary: ?ResourceSummary };

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn valid(s: []const u8, tool: bool) bool {
    if (s.len == 0 or s.len > 128) return false;
    for (s) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-' and !(tool and ch == '.')) return false;
    return true;
}

fn exposureMode(value: Value) !ExposureMode {
    if (value != .string) return error.InvalidMcpToolExposure;
    if (eq(value.string, "codemode") or eq(value.string, "codemode-deferred")) return .codemode;
    if (eq(value.string, "deferred")) return .deferred;
    if (eq(value.string, "direct")) return .direct;
    if (eq(value.string, "hidden")) return .hidden;
    return error.InvalidMcpToolExposure;
}

fn parseExposurePolicy(a: Allocator, server: Value) !ExposurePolicy {
    if (server != .object) return error.InvalidMcpToolExposure;
    var policy: ExposurePolicy = .{};
    if (server.object.get("exposure")) |value| policy.inherited = try exposureMode(value);
    if (server.object.get("toolExposure")) |value| {
        if (value != .object or value.object.count() > max_exposure_rules) return error.InvalidMcpToolExposure;
        const rules = try a.alloc(ExposureRule, value.object.count());
        // Value.ObjectMap iterates in JSON insertion order. Do not sort
        // wildcard rules; the first matching declaration is significant.
        var it = value.object.iterator();
        for (rules) |*rule| {
            const item = it.next().?;
            const pattern = item.key_ptr.*;
            if (pattern.len == 0 or pattern.len > 128) return error.InvalidMcpToolExposure;
            var parts = std.mem.splitScalar(u8, pattern, '*');
            while (parts.next()) |part| {
                if (part.len != 0 and !valid(part, true)) return error.InvalidMcpToolExposure;
            }
            rule.* = .{
                .pattern = pattern,
                .mode = try exposureMode(item.value_ptr.*),
                .wildcard = std.mem.indexOfScalar(u8, pattern, '*') != null,
            };
        }
        policy.rules = rules;
    }
    return policy;
}

fn matchesExposurePattern(pattern: []const u8, name: []const u8) bool {
    const first = std.mem.indexOfScalar(u8, pattern, '*') orelse return eq(pattern, name);
    var last = first;
    for (pattern, 0..) |ch, index| {
        if (ch == '*') last = index;
    }
    const prefix = pattern[0..first];
    const suffix = pattern[last + 1 ..];
    if (prefix.len + suffix.len > name.len or !std.mem.startsWith(u8, name, prefix) or
        !std.mem.endsWith(u8, name, suffix)) return false;
    if (first == last) return true;
    // Every inner literal has an unconstrained star on both sides. Its
    // first occurrence leaves maximal room for the remaining literals.
    var remaining = name[prefix.len .. name.len - suffix.len];
    var parts = std.mem.splitScalar(u8, pattern[first + 1 .. last], '*');
    while (parts.next()) |part| {
        if (part.len == 0) continue;
        const at = std.mem.indexOf(u8, remaining, part) orelse return false;
        remaining = remaining[at + part.len ..];
    }
    return true;
}

fn validResourceReadUri(uri: []const u8) bool {
    const scheme = "urn:";
    if (uri.len > max_resource_read_uri or !std.mem.startsWith(u8, uri, scheme)) return false;
    const rest = uri[scheme.len..];
    const split = std.mem.indexOfScalar(u8, rest, ':') orelse return false;
    const namespace = rest[0..split];
    const identifier = rest[split + 1 ..];
    if (namespace.len < 2 or namespace.len > 32 or identifier.len == 0) return false;
    if (!std.ascii.isAlphanumeric(namespace[0]) or !std.ascii.isAlphanumeric(namespace[namespace.len - 1]) or
        !std.ascii.isAlphanumeric(identifier[0])) return false;
    for (namespace) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-') return false;
    for (identifier) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-' and ch != '.' and ch != ':') return false;
    }
    return true;
}

fn portNumber(s: []const u8) !u16 {
    if (s.len < 4 or s.len > 5 or s[0] == '0') return error.InvalidMcpPort;
    for (s) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidMcpPort;
    const p = std.fmt.parseInt(u16, s, 10) catch return error.InvalidMcpPort;
    if (p < 1024) return error.InvalidMcpPort;
    return p;
}

fn loopback(s: []const u8) ?u16 {
    const prefix = "http://127.0.0.1:";
    const tail = "/mcp";
    if (s.len <= prefix.len + tail.len or !std.mem.startsWith(u8, s, prefix) or !std.mem.endsWith(u8, s, tail)) return null;
    return portNumber(s[prefix.len .. s.len - tail.len]) catch null;
}

/// Config contents are untrusted until classified. Display the names only;
/// do not print URLs, environment values, server errors or descriptions.
fn inspect(a: Allocator, bytes: []const u8) ![]const Server {
    return inspectFor(a, bytes, false);
}

fn inspectFor(a: Allocator, bytes: []const u8, project: bool) ![]const Server {
    return inspectServers(a, bytes, project, null);
}

fn inspectServers(a: Allocator, bytes: []const u8, project: bool, selection: ?*ExposureSelection) ![]const Server {
    if (bytes.len > max_bytes) return error.McpConfigTooLarge;
    try wire.checkJson(a, bytes);
    const root = try std.json.parseFromSliceLeaky(Value, a, bytes, .{});
    if (root != .object) return error.InvalidMcpConfig;
    const entries = root.object.get("mcpServers") orelse return error.InvalidMcpConfig;
    if (entries != .object or entries.object.count() > 128) return error.InvalidMcpConfig;
    var names: std.StringHashMapUnmanaged(void) = .empty;
    var servers: std.ArrayList(Server) = .empty;
    var it = entries.object.iterator();
    while (it.next()) |item| {
        const name = item.key_ptr.*;
        const v = item.value_ptr.*;
        if (!valid(name, false) or v != .object) return error.InvalidMcpConfig;
        if (project and v.object.contains("auth")) return error.ProjectMcpAuthNotPermitted;
        if (project and !v.object.contains("command") and !v.object.contains("url") and
            (v.object.count() != 1 or !v.object.contains("enabled"))) return error.InvalidMcpConfig;
        const normal = try a.dupe(u8, name);
        std.mem.replaceScalar(u8, normal, '-', '_');
        if ((try names.getOrPut(a, normal)).found_existing) return error.DuplicateMcpServer;
        const enabled = v.object.get("enabled") orelse Value{ .bool = true };
        if (enabled != .bool) return error.InvalidMcpConfig;
        var info = Server{ .name = name, .enabled = enabled.bool, .kind = .override };
        if (v.object.get("command")) |cmd| {
            if (cmd != .string or cmd.string.len == 0 or v.object.contains("url")) return error.InvalidMcpConfig;
            info.kind = .stdio;
        } else if (v.object.get("url")) |url| {
            if (url != .string or url.string.len == 0) return error.InvalidMcpConfig;
            info.kind = .http;
            // The opted, exact base row may carry only these inert policy keys.
            // It must still pass the same enabled literal-loopback/port gate.
            const view: ?*ExposureSelection = view: {
                if (project) break :view null;
                const candidate = selection orelse break :view null;
                break :view if (eq(name, candidate.name)) candidate else null;
            };
            var plain = true;
            var fields = v.object.iterator();
            while (fields.next()) |kv| {
                const key = kv.key_ptr.*;
                if (eq(key, "url") or eq(key, "enabled") or eq(key, "description")) continue;
                if (view != null and (eq(key, "exposure") or eq(key, "toolExposure"))) continue;
                plain = false;
            }
            if (plain) {
                if (loopback(url.string)) |port| {
                    info.kind = .loopback;
                    info.port = port;
                    if (view) |selected| {
                        if (info.enabled and port == selected.port) selected.configuration = v;
                    }
                }
            }
        } else if (!v.object.contains("enabled")) return error.InvalidMcpConfig;
        try servers.append(a, info);
    }
    return servers.items;
}

pub const ConfigKind = enum { stdio, http, loopback };
pub const ConfigScope = enum { user, project, project_override };

/// Redacted display record. A kind is classification, not authority.
pub const ConfigServer = struct {
    name: []const u8,
    kind: ConfigKind,
    enabled: bool,
    scope: ConfigScope,
};

pub const ConfigSnapshot = struct {
    memory: std.heap.ArenaAllocator,
    servers: []const ConfigServer,

    pub fn deinit(self: *ConfigSnapshot) void {
        self.memory.deinit();
        self.* = undefined;
    }
};

/// Preview an explicit user configuration and, optionally, a project
/// overlay as owned display rows. Neither input grants project trust.
/// Only the display fields survive parsing; no address, port, command,
/// argument, environment, description or credentials escape the parser.
/// No file, environment lookup or server connection is performed.
pub fn inspectConfig(gpa: Allocator, user_json: []const u8, project_json: ?[]const u8) !ConfigSnapshot {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const base = try inspect(a, user_json);
    const overlay = if (project_json) |raw| try inspectFor(a, raw, true) else &.{};
    const redacted = try preview(a, base, overlay);
    var memory = std.heap.ArenaAllocator.init(gpa);
    errdefer memory.deinit();
    const out = memory.allocator();
    const rows = try out.alloc(ConfigServer, redacted.len);
    for (rows, redacted) |*dst, row| {
        dst.* = row;
        dst.name = try out.dupe(u8, row.name);
    }
    return .{ .memory = memory, .servers = rows };
}

/// Recognized containers only, not automatic client discovery. Codex TOML
/// is deliberately not accepted by this JSON-only review.
pub const MigrationSource = enum { pi_json, vscode_json, opencode_json };
pub const MigrationTransport = enum { stdio, http, unsupported };
pub const MigrationCollision = enum { none, same_name, normalized_name };
pub const MigrationRow = struct {
    /// Display name only, validated against the existing Pi name grammar.
    name: []const u8,
    enabled: bool,
    transport: MigrationTransport,
    collision: MigrationCollision,
    manual_values: bool,
    credential_fields_present: bool,
};

pub const MigrationSnapshot = struct {
    memory: std.heap.ArenaAllocator,
    rows: []const MigrationRow,

    pub fn deinit(self: *MigrationSnapshot) void {
        self.memory.deinit();
        self.* = undefined;
    }
};

fn nonemptyString(v: ?Value) bool {
    const item = v orelse return false;
    return item == .string and item.string.len != 0;
}

fn httpShape(v: ?Value) bool {
    const item = v orelse return false;
    return item == .string and
        (std.mem.startsWith(u8, item.string, "https://") or std.mem.startsWith(u8, item.string, "http://"));
}

fn commandArrayShape(v: ?Value) bool {
    const item = v orelse return false;
    if (item != .array or item.array.items.len == 0 or item.array.items.len > 128) return false;
    if (!nonemptyString(item.array.items[0])) return false;
    for (item.array.items) |arg| if (arg != .string) return false;
    return true;
}

fn migrationTransport(source: MigrationSource, data: Value) MigrationTransport {
    const object = data.object;
    const command = object.get("command");
    const url = object.get("url");
    const kind = object.get("type");
    if (kind) |tag| if (tag != .string) return .unsupported;
    if (command != null and url != null) return .unsupported;
    if (source == .opencode_json) {
        const tag = kind orelse return .unsupported;
        if (eq(tag.string, "local") and commandArrayShape(command)) return .stdio;
        if (eq(tag.string, "remote") and httpShape(url)) return .http;
        return .unsupported;
    }
    if (nonemptyString(command) and (kind == null or eq(kind.?.string, "stdio"))) return .stdio;
    if (httpShape(url) and (kind == null or eq(kind.?.string, "http"))) return .http;
    return .unsupported;
}

fn wantsManualText(value: Value) bool {
    return value == .string and
        (std.mem.indexOf(u8, value.string, "$" ++ "{") != null or std.mem.indexOf(u8, value.string, "{env:") != null);
}

fn needsManualValues(data: Value) bool {
    for ([_][]const u8{ "command", "args", "url", "env", "environment" }) |key| {
        const item = data.object.get(key) orelse continue;
        switch (item) {
            .string => if (wantsManualText(item)) return true,
            .array => |list| {
                for (list.items) |element| if (wantsManualText(element)) return true;
            },
            .object => |obj| {
                var each = obj.iterator();
                while (each.next()) |pair| if (wantsManualText(pair.value_ptr.*)) return true;
            },
            else => {},
        }
    }
    return false;
}

/// Inspect a caller-supplied JSON configuration and, optionally, compare
/// names against the caller's Pi-style config. Do not convert or emit an
/// executable config. No discovery, connections, substitutions or writes.
pub fn inspectMigration(gpa: Allocator, source: MigrationSource, bytes: []const u8, existing: ?[]const u8) !MigrationSnapshot {
    if (bytes.len > max_bytes) return error.McpConfigTooLarge;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    try wire.checkJson(a, bytes);
    const outer = try std.json.parseFromSliceLeaky(Value, a, bytes, .{});
    if (outer != .object) return error.InvalidMcpConfig;
    const container = switch (source) {
        .pi_json => "mcpServers",
        .vscode_json => "servers",
        .opencode_json => "mcp",
    };
    const items = outer.object.get(container) orelse return error.InvalidMcpConfig;
    if (items != .object or items.object.count() > 128) return error.InvalidMcpConfig;
    var target: std.StringHashMapUnmanaged([]const u8) = .empty;
    if (existing) |raw| {
        const now = try inspect(a, raw);
        for (now) |server| {
            if (server.kind == .override) return error.InvalidMcpConfig;
            const key = try std.mem.replaceOwned(u8, a, server.name, "-", "_");
            try target.put(a, key, server.name);
        }
    }
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var memory = std.heap.ArenaAllocator.init(gpa);
    errdefer memory.deinit();
    const owned = memory.allocator();
    const rows = try owned.alloc(MigrationRow, items.object.count());
    var count: usize = 0;
    var iter = items.object.iterator();
    while (iter.next()) |pair| {
        const name = pair.key_ptr.*;
        const data = pair.value_ptr.*;
        if (!valid(name, false) or data != .object) return error.InvalidMcpConfig;
        const key = try std.mem.replaceOwned(u8, a, name, "-", "_");
        if ((try seen.getOrPut(a, key)).found_existing) return error.DuplicateMcpServer;
        const enabled = data.object.get("enabled") orelse Value{ .bool = true };
        if (enabled != .bool) return error.InvalidMcpConfig;
        const collision: MigrationCollision = if (target.get(key)) |spelling|
            if (eq(spelling, name)) .same_name else .normalized_name
        else
            .none;
        rows[count] = .{
            .name = try owned.dupe(u8, name),
            .enabled = enabled.bool,
            .transport = migrationTransport(source, data),
            .collision = collision,
            .manual_values = needsManualValues(data),
            .credential_fields_present = data.object.contains("auth") or data.object.contains("oauth") or
                data.object.contains("headers") or data.object.contains("env") or data.object.contains("environment"),
        };
        count += 1;
    }
    return .{ .memory = memory, .rows = rows };
}

fn configKind(kind: Kind) ConfigKind {
    return switch (kind) {
        .stdio => .stdio,
        .http => .http,
        .loopback => .loopback,
        .override => unreachable,
    };
}

/// A display record cannot be used to connect to any server.
fn preview(a: Allocator, base: []const Server, overlay: []const Server) ![]const ConfigServer {
    var lookup: std.StringHashMapUnmanaged(usize) = .empty;
    var rows: std.ArrayList(ConfigServer) = .empty;
    for (base) |v| {
        if (v.kind == .override) return error.InvalidMcpConfig;
        const slot = try lookup.getOrPut(a, try std.mem.replaceOwned(u8, a, v.name, "-", "_"));
        if (slot.found_existing) return error.DuplicateMcpServer;
        slot.value_ptr.* = rows.items.len;
        try rows.append(a, .{ .name = v.name, .kind = configKind(v.kind), .enabled = v.enabled, .scope = .user });
    }
    for (overlay) |v| {
        const key = try std.mem.replaceOwned(u8, a, v.name, "-", "_");
        if (lookup.get(key)) |index| {
            if (!eq(rows.items[index].name, v.name)) return error.DuplicateMcpServer;
            if (v.kind == .override) {
                rows.items[index].enabled = v.enabled;
                rows.items[index].scope = .project_override;
            } else {
                rows.items[index] = .{ .name = v.name, .kind = configKind(v.kind), .enabled = v.enabled, .scope = .project };
            }
        } else {
            if (v.kind == .override) return error.UnknownMcpServer;
            const slot = try lookup.getOrPut(a, key);
            if (slot.found_existing) return error.DuplicateMcpServer;
            slot.value_ptr.* = rows.items.len;
            try rows.append(a, .{ .name = v.name, .kind = configKind(v.kind), .enabled = v.enabled, .scope = .project });
        }
    }
    return rows.items;
}

const preview_separators = if (@import("builtin").os.tag == .windows) "/\\" else "/";

fn previewRoot(path: []const u8) !usize {
    if (path.len == 0 or path.len > 4096) return error.InvalidMcpPreviewPath;
    if (comptime @import("builtin").os.tag == .windows) {
        if (std.mem.indexOfScalar(u8, preview_separators, path[0]) != null) return error.InvalidMcpPreviewPath;
        if (path.len > 1 and path[1] == ':') {
            if (path.len < 4 or !std.ascii.isAlphabetic(path[0]) or std.mem.indexOfScalar(u8, preview_separators, path[2]) == null) return error.InvalidMcpPreviewPath;
            return 3;
        }
        return 0;
    }
    return if (path[0] == '/') 1 else 0;
}

fn checkPreviewPath(path: []const u8) !usize {
    const start = try previewRoot(path);
    var parts = std.mem.splitAny(u8, path[start..], preview_separators);
    var count: usize = 0;
    while (parts.next()) |part| {
        count += 1;
        if (count > 64 or part.len == 0 or eq(part, ".") or eq(part, "..")) return error.InvalidMcpPreviewPath;
        for (part) |b| if (b < 0x20 or b == 0x7f or b == ':' or b == '\\') return error.InvalidMcpPreviewPath;
        if (comptime @import("builtin").os.tag == .windows) {
            if (std.mem.indexOfAny(u8, part, "<>|?*\"") != null) return error.InvalidMcpPreviewPath;
            if (part[part.len - 1] == '.' or part[part.len - 1] == ' ') return error.InvalidMcpPreviewPath;
            const name = part[0 .. std.mem.indexOfScalar(u8, part, '.') orelse part.len];
            for ([_][]const u8{ "CON", "AUX", "PRN", "NUL", "CONIN$", "CONOUT$" }) |reserved| {
                if (std.ascii.eqlIgnoreCase(name, reserved)) return error.InvalidMcpPreviewPath;
            }
            if (name.len == 4 and std.ascii.isDigit(name[3]) and
                (std.ascii.eqlIgnoreCase(name[0..3], "COM") or std.ascii.eqlIgnoreCase(name[0..3], "LPT"))) return error.InvalidMcpPreviewPath;
        }
    }
    if (count == 0 or !std.mem.endsWith(u8, path, ".json")) return error.InvalidMcpPreviewPath;
    return start;
}

fn readPreviewInput(a: Allocator, io: Io, path: []const u8, start: usize) ![]const u8 {
    var dir = Io.Dir.cwd();
    var own_dir = false;
    defer if (own_dir) dir.close(io);
    if (start != 0) {
        dir = try Io.Dir.openDirAbsolute(io, path[0..start], .{ .follow_symlinks = false });
        own_dir = true;
    }
    var remaining = path[start..];
    while (std.mem.indexOfAny(u8, remaining, preview_separators)) |cut| {
        const component = remaining[0..cut];
        const named = try dir.statFile(io, component, .{ .follow_symlinks = false });
        if (named.kind != .directory) return error.InvalidMcpPreviewPath;
        const next = try dir.openDir(io, component, .{ .follow_symlinks = false });
        errdefer next.close(io);
        const opened = try next.stat(io);
        if (opened.kind != .directory or opened.inode != named.inode) return error.InvalidMcpPreviewPath;
        if (own_dir) dir.close(io);
        dir = next;
        own_dir = true;
        remaining = remaining[cut + 1 ..];
    }
    const named = try dir.statFile(io, remaining, .{ .follow_symlinks = false });
    if (named.kind != .file or named.size > max_bytes) return error.InvalidMcpConfig;
    const handle = try dir.openFile(io, remaining, .{ .mode = .read_only, .allow_directory = false, .follow_symlinks = false });
    // Zig 0.16.0 opens no-follow Windows handles asynchronously but leaves
    // the File flag clear. Reflect the real handle mode without reopening it.
    const target = @import("builtin");
    const version = target.zig_version;
    const file = if (comptime target.os.tag == .windows and version.major == 0 and version.minor == 16 and version.patch == 0) file: {
        var adjusted = handle;
        adjusted.flags.nonblocking = true;
        break :file adjusted;
    } else handle;
    defer file.close(io);
    const opened = try file.stat(io);
    if (opened.kind != .file or opened.inode != named.inode or opened.size > max_bytes) return error.InvalidMcpConfig;
    var data: std.ArrayList(u8) = .empty;
    var buffer: [4096]u8 = undefined;
    var reader: Io.File.Reader = .init(file, io, &buffer);
    while (true) {
        const byte = reader.interface.takeByte() catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (data.items.len == max_bytes) return error.InvalidMcpConfig;
        try data.append(a, byte);
    }
    if (opened.size != data.items.len) return error.InvalidMcpConfig;
    return data.items;
}

fn field(obj: Value, key: []const u8) !Value {
    if (obj != .object) return error.InvalidMcpResponse;
    return obj.object.get(key) orelse return error.InvalidMcpResponse;
}

fn response(a: Allocator, raw: []const u8, id: usize) !Value {
    try wire.checkJson(a, raw);
    const obj = try std.json.parseFromSliceLeaky(Value, a, raw, .{});
    const rpc = try field(obj, "jsonrpc");
    const actual = try field(obj, "id");
    if (rpc != .string or !eq(rpc.string, "2.0") or actual != .integer or actual.integer != id or obj.object.contains("method")) return error.InvalidMcpResponse;
    if (obj.object.contains("error")) return error.McpRemoteFailure;
    const result = try field(obj, "result");
    if (result != .object) return error.InvalidMcpResponse;
    return result;
}

/// Stop at the first matching RPC reply; a server may leave SSE open.
/// Only accept data frames, comments or transport metadata, not requests.
fn eventStream(a: Allocator, reader: *Io.Reader, id: usize) !Value {
    var line: std.ArrayList(u8) = .empty;
    var data: std.ArrayList(u8) = .empty;
    for (0..max_bytes) |_| {
        const ch = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => return error.IncompleteMcpStream,
            else => return err,
        };
        if (ch != '\n') {
            try line.append(a, ch);
            continue;
        }
        const body = std.mem.trimEnd(u8, line.items, "\r");
        if (body.len == 0) {
            if (data.items.len > 0) return response(a, data.items, id);
        } else if (std.mem.startsWith(u8, body, "data:")) {
            if (data.items.len != 0) try data.append(a, '\n');
            try data.appendSlice(a, std.mem.trimStart(u8, body[5..], " "));
        }
        line.clearRetainingCapacity();
    }
    return error.McpResponseTooLarge;
}

fn decodeResourceRead(a: Allocator, result: Value, requested: []const u8) ![]const u8 {
    const contents = field(result, "contents") catch return error.InvalidMcpResourceRead;
    if (contents != .array or contents.array.items.len != 1) return error.InvalidMcpResourceRead;
    const entry = contents.array.items[0];
    const uri = field(entry, "uri") catch return error.InvalidMcpResourceRead;
    const mime = field(entry, "mimeType") catch return error.InvalidMcpResourceRead;
    const body = field(entry, "text") catch return error.InvalidMcpResourceRead;
    if (uri != .string or !eq(uri.string, requested) or mime != .string or !eq(mime.string, "text/plain") or
        body != .string or entry.object.contains("blob")) return error.InvalidMcpResourceRead;
    if (body.string.len > max_resource_read_text) return error.McpResourceTextTooLarge;
    if (!std.unicode.utf8ValidateSlice(body.string)) return error.InvalidMcpResourceRead;
    return a.dupe(u8, body.string);
}

fn requireStatelessTemplateResponse(head: std.http.Client.Response.Head) !void {
    var received = head.iterateHeaders();
    while (received.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "Mcp-Session-Id")) return error.McpTemplateSessionNotPermitted;
    }
}

const Client = struct {
    arena: Allocator,
    io: Io,
    url: []const u8,
    version: ?[]const u8 = null,
    session: ?[]const u8 = null,
    stateless: bool = false,

    fn post(self: *Client, id: ?usize, method: []const u8, params: anytype) !Value {
        const a = self.arena;
        const payload = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .id = id, .method = method, .params = params }, .{ .emit_null_optional_fields = false });
        var headers: [3]std.http.Header = undefined;
        headers[0] = .{ .name = "Accept", .value = "application/json, text/event-stream" };
        var n: usize = 1;
        if (self.version) |v| {
            headers[n] = .{ .name = "MCP-Protocol-Version", .value = v };
            n += 1;
        }
        if (self.session) |s| {
            headers[n] = .{ .name = "Mcp-Session-Id", .value = s };
            n += 1;
        }
        // Do not initialize proxy variables or ambient credentials. The
        // destination is compiled from an explicitly confirmed numeric port.
        var http = std.http.Client{ .allocator = a, .io = self.io };
        defer http.deinit();
        var req = try http.request(.POST, try std.Uri.parse(self.url), .{
            .keep_alive = false,
            .redirect_behavior = .unhandled,
            .extra_headers = headers[0..n],
            .headers = .{ .content_type = .{ .override = "application/json" }, .accept_encoding = .omit },
        });
        defer req.deinit();
        try req.sendBodyComplete(payload);
        var res = try req.receiveHead(&.{});
        if (self.stateless) try requireStatelessTemplateResponse(res.head);
        const status = @intFromEnum(res.head.status);
        if (id == null) {
            if (status != 202 or (res.head.content_length orelse 0) != 0) return error.InvalidMcpNotification;
            return .null;
        }
        if (status != 200 or res.head.content_encoding != .identity) return error.InvalidMcpResponse;
        if ((res.head.content_length orelse 0) > max_bytes) return error.McpResponseTooLarge;
        if (self.version == null and !self.stateless) {
            var it = res.head.iterateHeaders();
            while (it.next()) |h| {
                if (!std.ascii.eqlIgnoreCase(h.name, "Mcp-Session-Id")) continue;
                if (self.session != null or h.value.len == 0 or h.value.len > 256) return error.InvalidMcpSession;
                for (h.value) |b| if (b < 33 or b > 126) return error.InvalidMcpSession;
                self.session = try a.dupe(u8, h.value);
            }
        }
        const mime = std.mem.trim(u8, std.mem.sliceTo(res.head.content_type orelse return error.InvalidMcpResponse, ';'), " \t");
        const stream = std.ascii.eqlIgnoreCase(mime, "text/event-stream");
        if (!stream and !std.ascii.eqlIgnoreCase(mime, "application/json")) return error.InvalidMcpResponse;
        var buf: [512]u8 = undefined;
        const reader = res.reader(&buf);
        if (stream) return eventStream(a, reader, id.?);
        return response(a, try reader.allocRemaining(a, .limited(max_bytes)), id.?);
    }

    fn list(self: *Client, summary: bool) !Inventory {
        const capabilities = try initializeProbeClient(self);
        return .{
            .tools = if (capabilities.object.contains("tools")) try self.listTools() else &.{},
            .resourceSummary = if (summary) try self.resources(capabilities.object.get("resources")) else null,
        };
    }

    fn resources(self: *Client, capability: ?Value) !ResourceSummary {
        return self.validateResourceInventory(capability, null, null);
    }

    fn listResourceUris(self: *Client) ![]const []const u8 {
        if (!self.stateless) return error.McpProbeNotPermitted;
        const capabilities = try initializeProbeClient(self);
        var uris: std.ArrayList([]const u8) = .empty;
        _ = try self.validateResourceInventory(capabilities.object.get("resources"), null, &uris);
        return uris.items;
    }

    fn readTextResource(self: *Client, uri: []const u8) ![]const u8 {
        if (!self.stateless or !validResourceReadUri(uri)) return error.McpProbeNotPermitted;
        const capabilities = try initializeProbeClient(self);
        // Do not post a read before the whole inventory validates, even if
        // the URI already appeared on an early page.
        _ = try self.validateResourceInventory(capabilities.object.get("resources"), uri, null);
        const result = try self.post(resource_read_id, "resources/read", .{ .uri = uri });
        return decodeResourceRead(self.arena, result, uri);
    }

    fn validateResourceInventory(self: *Client, capability: ?Value, requested: ?[]const u8, projection: ?*std.ArrayList([]const u8)) !ResourceSummary {
        // Inventory names and URIs remain inert. These optional views only
        // consume exact opaque identifiers, never a destination or body.
        const offered = capability orelse {
            if (requested != null) return error.McpResourceNotListed;
            return .{};
        };
        if (offered != .object) return error.InvalidMcpResources;
        const a = self.arena;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var cursors: std.StringHashMapUnmanaged(void) = .empty;
        var cursor: ?[]const u8 = null;
        for (0..max_pages) |page| {
            const result = try self.post(2 + max_pages + page, "resources/list", .{ .cursor = cursor });
            const list_value = try field(result, "resources");
            if (list_value != .array or list_value.array.items.len > max_resources - seen.count()) return error.InvalidMcpResources;
            for (list_value.array.items) |item| {
                const uri = try field(item, "uri");
                const name = try field(item, "name");
                if (uri != .string or uri.string.len == 0 or uri.string.len > 2048 or
                    name != .string or name.string.len == 0 or name.string.len > 512)
                    return error.InvalidMcpResources;
                for (uri.string) |byte| if (byte <= 0x20 or byte >= 0x7f) return error.InvalidMcpResources;
                _ = std.Uri.parse(uri.string) catch return error.InvalidMcpResources;
                if ((try seen.getOrPut(a, uri.string)).found_existing) return error.DuplicateMcpResource;
                if (projection) |uris| {
                    // Unsupported entries still count and participate in
                    // duplicate validation; only their projection is skipped.
                    if (validResourceReadUri(uri.string)) try uris.append(a, uri.string);
                }
            }
            if (result.object.get("nextCursor")) |next| {
                if (next != .string or next.string.len == 0 or next.string.len > 2048 or
                    (try cursors.getOrPut(a, next.string)).found_existing) return error.InvalidMcpCursor;
                cursor = next.string;
            } else {
                if (requested) |uri| {
                    if (!seen.contains(uri)) return error.McpResourceNotListed;
                }
                return .{ .advertised = true, .count = seen.count(), .pages = page + 1 };
            }
        }
        return error.TooManyMcpPages;
    }

    fn listTools(self: *Client) ![]const []const u8 {
        const a = self.arena;
        var names: std.StringHashMapUnmanaged(void) = .empty;
        var tools: std.ArrayList([]const u8) = .empty;
        var cursors: std.StringHashMapUnmanaged(void) = .empty;
        var cursor: ?[]const u8 = null;
        for (0..max_pages) |page| {
            const result = try self.post(2 + page, "tools/list", .{ .cursor = cursor });
            const list_value = try field(result, "tools");
            if (list_value != .array or list_value.array.items.len > max_tools - tools.items.len) return error.InvalidMcpTools;
            for (list_value.array.items) |tool| {
                const name = try field(tool, "name");
                if (name != .string or !valid(name.string, true) or (try field(tool, "inputSchema")) != .object) return error.InvalidMcpTools;
                if ((try names.getOrPut(a, name.string)).found_existing) return error.DuplicateMcpTool;
                try tools.append(a, name.string);
            }
            if (result.object.get("nextCursor")) |next| {
                if (next != .string or next.string.len == 0 or next.string.len > 2048 or (try cursors.getOrPut(a, next.string)).found_existing) return error.InvalidMcpCursor;
                cursor = next.string;
            } else return tools.items;
        }
        return error.TooManyMcpPages;
    }
};

fn initializeProbeClient(client: anytype) !Value {
    const init = try client.post(1, "initialize", .{
        .protocolVersion = protocol,
        .capabilities = struct {}{},
        .clientInfo = .{ .name = "pi-zig", .version = @import("../config.zig").version },
    });
    const ver = try field(init, "protocolVersion");
    if (ver != .string or !(eq(ver.string, protocol) or eq(ver.string, "2025-06-18") or eq(ver.string, "2025-03-26"))) return error.UnsupportedMcpVersion;
    client.version = ver.string;
    const capabilities = try field(init, "capabilities");
    if (capabilities != .object) return error.InvalidMcpResponse;
    _ = try client.post(null, "notifications/initialized", struct {}{});
    return capabilities;
}

const first_template_id = 2 + 2 * max_pages;
const resource_read_id = first_template_id + max_pages;

fn templateInventory(client: anytype) !ResourceTemplateSummary {
    const capabilities = try initializeProbeClient(client);
    const resources_capability = capabilities.object.get("resources") orelse return .{};
    if (resources_capability != .object) return error.InvalidMcpTemplates;

    const a = client.arena;
    var identities: std.StringHashMapUnmanaged(void) = .empty;
    var cursors: std.StringHashMapUnmanaged(void) = .empty;
    var cursor: ?[]const u8 = null;
    for (0..max_pages) |page| {
        const result = try client.post(first_template_id + page, "resources/templates/list", .{ .cursor = cursor });
        const list_value = try field(result, "resourceTemplates");
        if (list_value != .array or list_value.array.items.len > max_resources - identities.count()) return error.InvalidMcpTemplates;
        for (list_value.array.items) |item| {
            const identity = try field(item, "uriTemplate");
            const name = try field(item, "name");
            if (identity != .string or identity.string.len == 0 or identity.string.len > 2048 or
                name != .string or name.string.len == 0 or name.string.len > 512)
                return error.InvalidMcpTemplates;
            // Never parse, expand or dereference a template. Its bounded
            // spelling is only an exact identity during this local report.
            for (identity.string) |byte| if (byte <= 0x20 or byte >= 0x7f) return error.InvalidMcpTemplates;
            if ((try identities.getOrPut(a, identity.string)).found_existing) return error.DuplicateMcpTemplate;
        }
        if (result.object.get("nextCursor")) |next| {
            if (next != .string or next.string.len == 0 or next.string.len > 2048 or
                (try cursors.getOrPut(a, next.string)).found_existing) return error.InvalidMcpCursor;
            cursor = next.string;
        } else return .{ .advertised = true, .count = identities.count(), .pages = page + 1 };
    }
    return error.TooManyMcpPages;
}

const Task = struct {
    client: Client,
    summary: bool = false,
    resource_uri: ?[]const u8 = null,
    done: Io.Event = .unset,

    fn work(self: *Task) anyerror!Inventory {
        defer self.done.set(self.client.io);
        return self.client.list(self.summary);
    }

    fn workResourceUris(self: *Task) anyerror![]const []const u8 {
        defer self.done.set(self.client.io);
        return self.client.listResourceUris();
    }

    fn workResourceRead(self: *Task) anyerror![]const u8 {
        defer self.done.set(self.client.io);
        return self.client.readTextResource(self.resource_uri.?);
    }

    fn workTemplates(self: *Task) anyerror!ResourceTemplateSummary {
        defer self.done.set(self.client.io);
        return templateInventory(&self.client);
    }
};

fn admittedLoopbackUrl(a: Allocator, server: Server, port: u16) ![]const u8 {
    if (port < 1024 or !server.enabled or server.kind != .loopback or server.port == null or server.port.? != port)
        return error.McpProbeNotPermitted;
    return std.fmt.allocPrint(a, "http://127.0.0.1:{d}/mcp", .{port});
}

fn runProbe(comptime Result: type, io: Io, task: *Task, comptime work: anytype) !Result {
    const timeout: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };
    const until = timeout.toDeadline(io);
    var future = try io.concurrent(work, .{task});
    while (!task.done.isSet()) {
        if (until.deadline.durationFromNow(io).raw.toNanoseconds() <= 0) {
            _ = future.cancel(io) catch {};
            return error.McpProbeTimeout;
        }
        task.done.waitTimeout(io, until) catch |err| switch (err) {
            error.Timeout => continue,
            else => {
                _ = future.cancel(io) catch {};
                return err;
            },
        };
    }
    return future.await(io);
}

fn probe(a: Allocator, io: Io, server: Server, port: u16, summary: bool) !ProbeResult {
    var task: Task = .{
        .client = .{ .arena = a, .io = io, .url = try admittedLoopbackUrl(a, server, port) },
        .summary = summary,
    };
    const items = try runProbe(Inventory, io, &task, Task.work);
    return .{
        .report = .{ .name = server.name, .port = port, .protocolVersion = task.client.version.?, .tools = items.tools },
        .resourceSummary = items.resourceSummary,
    };
}

fn probeResourceUris(a: Allocator, io: Io, server: Server, port: u16) ![]const []const u8 {
    var task: Task = .{
        .client = .{ .arena = a, .io = io, .url = try admittedLoopbackUrl(a, server, port), .stateless = true },
    };
    return runProbe([]const []const u8, io, &task, Task.workResourceUris) catch |err| {
        if (err == error.McpTemplateSessionNotPermitted) return error.McpResourceSessionNotPermitted;
        return err;
    };
}

fn readResource(a: Allocator, io: Io, server: Server, port: u16, uri: []const u8) ![]const u8 {
    var task: Task = .{
        .client = .{ .arena = a, .io = io, .url = try admittedLoopbackUrl(a, server, port), .stateless = true },
        .resource_uri = uri,
    };
    return runProbe([]const u8, io, &task, Task.workResourceRead) catch |err| {
        // Reuse the SDK's unchanged stateless response check.
        if (err == error.McpTemplateSessionNotPermitted) return error.McpResourceSessionNotPermitted;
        return err;
    };
}

/// Probe only a stateless numeric-loopback service the SDK host explicitly
/// authorized. The fixed handshake and template inventory never activate
/// tools or read a resource. No endpoint, HTTP metadata or text is returned.
pub fn summarizeResourceTemplates(gpa: Allocator, io: Io, target: ResourceTemplateProbe) !ResourceTemplateSummary {
    if (!valid(target.name, false) or target.port < 1024) return error.McpProbeNotPermitted;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const servers = try inspect(a, target.configuration);
    const server = for (servers) |entry| {
        if (eq(entry.name, target.name)) break entry;
    } else return error.McpProbeNotPermitted;
    var task: Task = .{
        .client = .{ .arena = a, .io = io, .url = try admittedLoopbackUrl(a, server, target.port), .stateless = true },
    };
    return runProbe(ResourceTemplateSummary, io, &task, Task.workTemplates);
}

fn print(a: Allocator, io: Io, json: bool, value: anytype, line: []const u8) !void {
    if (json) {
        try render.writeAll(io, try std.json.Stringify.valueAlloc(a, value, .{}));
        try render.writeAll(io, "\n");
    } else try render.printLine(io, line);
}

fn printInventoryDocument(a: Allocator, io: Io, rows: []const ConfigServer) !void {
    const DocumentServer = struct { name: []const u8, enabled: bool, scope: ConfigScope };
    const servers = try a.alloc(DocumentServer, rows.len);
    for (rows, servers) |row, *projected| {
        projected.* = .{ .name = row.name, .enabled = row.enabled, .scope = row.scope };
    }
    // Validation errors still fail the entire command rather than emitting data.
    return print(a, io, true, .{ .servers = servers, .errors = @as([]const []const u8, &.{}) }, "");
}

fn printExposureView(a: Allocator, io: Io, json: bool, policy: ExposurePolicy, names: []const []const u8) !void {
    var rows: std.ArrayList(ExposureRow) = .empty;
    for (names) |name| {
        const mode = policy.modeFor(name);
        if (mode != .hidden) try rows.append(a, .{ .name = name, .mode = mode });
    }
    if (json) return print(a, io, true, .{ .tools = rows.items }, "");
    var output: Io.Writer.Allocating = .init(a);
    defer output.deinit();
    for (rows.items) |row| try output.writer.print("{s}\t{s}\n", .{ row.name, @tagName(row.mode) });
    try render.writeAll(io, output.written());
}

/// No automatic connections. Even a matching mcp.json entry requires both
/// an explicit server name and an independently pinned high-numbered port.
pub fn run(gpa: Allocator, io: Io, agent_dir: ?[]const u8, args: []const []const u8, offline: bool) !void {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    if (args.len == 0 or !eq(args[0], "list")) return error.ExpectedMcpList;
    var explicit: ?[]const u8 = null;
    var json_document = false;
    var project: ?[]const u8 = null;
    var name: ?[]const u8 = null;
    var port: ?u16 = null;
    var json = false;
    var resource_summary = false;
    var resource_uris = false;
    var tool_exposure = false;
    var resource_uri: ?[]const u8 = null;
    var local_only = offline;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const flag = args[i];
        if (eq(flag, "--json-document")) {
            if (json_document) return error.InvalidMcpArguments;
            json_document = true;
            continue;
        }
        if (eq(flag, "--json")) {
            json = true;
            continue;
        }
        if (eq(flag, "--resource-uris")) {
            if (resource_uris or resource_summary or tool_exposure or resource_uri != null) return error.InvalidMcpArguments;
            resource_uris = true;
            continue;
        }
        if (eq(flag, "--resource-summary")) {
            if (resource_summary or resource_uris) return error.InvalidMcpArguments;
            resource_summary = true;
            continue;
        }
        if (eq(flag, "--tool-exposure")) {
            if (tool_exposure or resource_uri != null or resource_uris) return error.InvalidMcpArguments;
            tool_exposure = true;
            continue;
        }
        if (eq(flag, "--offline") or eq(flag, "--no-mcp") or eq(flag, "--no-extensions") or eq(flag, "-ne")) {
            local_only = true;
            continue;
        }
        i += 1;
        if (i >= args.len or args[i].len == 0 or std.mem.startsWith(u8, args[i], "--")) return error.InvalidMcpArguments;
        if (eq(flag, "--config") and explicit == null) {
            explicit = args[i];
        } else if (eq(flag, "--project-config") and project == null) {
            project = args[i];
        } else if (eq(flag, "--probe") and name == null and valid(args[i], false)) {
            name = args[i];
        } else if (eq(flag, "--port") and port == null) {
            port = try portNumber(args[i]);
        } else if (eq(flag, "--read-resource") and resource_uri == null and !tool_exposure and !resource_uris) {
            if (!validResourceReadUri(args[i])) return error.InvalidMcpResourceUri;
            resource_uri = args[i];
        } else return error.InvalidMcpArguments;
    }
    if (json_document and (json or port != null or name != null or resource_summary or tool_exposure or resource_uri != null))
        return error.InvalidMcpArguments;
    if (project) |project_path| {
        // An overlay never activates a project configuration.
        if (port != null or name != null or resource_summary or tool_exposure or resource_uri != null or resource_uris) return error.McpProbeDisabled;
        const base_path = explicit orelse return error.InvalidMcpArguments;
        const base_start = try checkPreviewPath(base_path);
        const project_start = try checkPreviewPath(project_path);
        const base = try inspect(a, try readPreviewInput(a, io, base_path, base_start));
        const overlay = try inspectFor(a, try readPreviewInput(a, io, project_path, project_start), true);
        const rows = try preview(a, base, overlay);
        if (json_document) return printInventoryDocument(a, io, rows);
        for (rows) |row| {
            const line = try std.fmt.allocPrint(a, "{s}\t{s}\t{s}\t{s}\t(not connected)", .{
                row.name, @tagName(row.kind), if (row.enabled) "enabled" else "disabled", @tagName(row.scope),
            });
            try print(a, io, json, row, line);
        }
        if (rows.len == 0 and !json) try render.printLine(io, "No configured MCP servers in the specified files.");
        return;
    }
    if ((port == null) != (name == null) or (port != null and explicit == null) or
        (resource_summary and name == null) or (tool_exposure and (name == null or resource_summary)))
        return error.InvalidMcpArguments;
    if (resource_uri != null and (!json or name == null or resource_summary)) return error.InvalidMcpArguments;
    if (resource_uris and (!json or name == null)) return error.InvalidMcpArguments;
    if (port != null and local_only) return error.McpProbeDisabled;
    const path = explicit orelse try std.fs.path.join(a, &.{ agent_dir orelse return error.NoAgentDir, "mcp.json" });
    const stat = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => if (explicit == null) {
            if (json_document) return printInventoryDocument(a, io, &.{});
            if (!json) try render.printLine(io, "No user MCP configuration.");
            return;
        } else return err,
        else => return err,
    };
    if (stat.kind != .file) return error.InvalidMcpConfig;
    const config_bytes = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_bytes));
    var selection: ExposureSelection = .{ .name = name orelse "", .port = port orelse 0 };
    const servers = if (tool_exposure)
        try inspectServers(a, config_bytes, false, &selection)
    else
        try inspect(a, config_bytes);
    if (json_document) return printInventoryDocument(a, io, try preview(a, servers, &.{}));
    for (servers) |entry| {
        if (name) |which| {
            if (!eq(which, entry.name)) continue;
            if (resource_uris) {
                const uris = try probeResourceUris(a, io, entry, port.?);
                return print(a, io, true, .{ .uris = uris }, "");
            }
            if (resource_uri) |uri| {
                const body = try readResource(a, io, entry, port.?, uri);
                return print(a, io, true, .{ .text = body }, "");
            }
            const policy: ?ExposurePolicy = if (tool_exposure)
                try parseExposurePolicy(a, selection.configuration orelse return error.McpProbeNotPermitted)
            else
                null;
            const result = try probe(a, io, entry, port.?, resource_summary);
            const report = result.report;
            if (policy) |chosen| return printExposureView(a, io, json, chosen, report.tools);
            const text = try std.fmt.allocPrint(a, "{s}  MCP {s}  {d} tool(s)", .{ entry.name, report.protocolVersion, report.tools.len });
            if (result.resourceSummary) |summary| {
                if (json) {
                    try print(a, io, true, .{
                        .name = report.name,
                        .port = report.port,
                        .protocolVersion = report.protocolVersion,
                        .tools = report.tools,
                        .resourceSummary = summary,
                    }, text);
                } else {
                    try render.printLine(io, text);
                    try render.printLine(io, if (summary.advertised)
                        try std.fmt.allocPrint(a, "{d} resource(s) across {d} page(s), contents not read", .{ summary.count, summary.pages })
                    else
                        "Resources were not advertised by this server.");
                }
            } else try print(a, io, json, report, text);
            if (!json) for (report.tools) |tool| try render.printLine(io, tool);
            return;
        }
        const text = try std.fmt.allocPrint(a, "{s}\t{s}\t{s}\t(not connected)", .{ entry.name, @tagName(entry.kind), if (entry.enabled) "enabled" else "disabled" });
        try print(a, io, json, entry, text);
    }
    if (name != null) return error.UnknownMcpServer;
    if (servers.len == 0 and !json) try render.printLine(io, "No configured MCP servers.");
}

test "MCP preview ignores connection material and rejects normalized cross-source collisions" {
    const t = std.testing;
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const base = try inspect(a, "{\"mcpServers\":{\"local-demo\":{\"url\":\"http://127.0.0.1:8080/mcp\"}}}");
    const both = try preview(a, base, try inspectFor(a, "{\"mcpServers\":{\"local-demo\":{\"enabled\":false}}}", true));
    try t.expectEqual(@as(usize, 1), both.len);
    try t.expect(both[0].kind == .loopback and !both[0].enabled and both[0].scope == .project_override);
    try t.expectError(error.DuplicateMcpServer, preview(a, base, try inspectFor(a, "{\"mcpServers\":{\"local_demo\":{\"enabled\":false}}}", true)));
    try t.expectError(error.UnknownMcpServer, preview(a, base, try inspectFor(a, "{\"mcpServers\":{\"unknown\":{\"enabled\":false}}}", true)));
    try t.expectError(error.InvalidMcpPreviewPath, checkPreviewPath("config/../overlay.json"));
    try t.expectError(error.InvalidMcpPreviewPath, checkPreviewPath("config//overlay.json"));
    try t.expectError(error.InvalidMcpPreviewPath, checkPreviewPath("config/overlay.jsonl"));
    try t.expectEqual(@as(usize, 0), try checkPreviewPath("config/overlay.json"));
    try t.expectError(error.ProjectMcpAuthNotPermitted, inspectFor(a, "{\"mcpServers\":{\"local-demo\":{\"url\":\"http://127.0.0.1:8080/mcp\",\"auth\":\"synthetic\"}}}", true));
}

test "owned MCP config preview retains only stable redacted rows" {
    const t = std.testing;
    const user = try t.allocator.dupe(u8,
        \\{"mcpServers":{"light":{"url":"http://127.0.0.1:8034/mcp"},"script":{"command":"NOT-RUN","args":["HIDDEN-ARG"],"env":{"SYNTHETIC":"HIDDEN-ENV"}}}}
    );
    defer t.allocator.free(user);
    const project = try t.allocator.dupe(u8,
        \\{"mcpServers":{"light":{"enabled":false},"imported":{"url":"https://fixture.invalid/no-connection","description":"HIDDEN-DESCRIPTION","headers":{"Authorization":"HIDDEN-HEADER"}}}}
    );
    defer t.allocator.free(project);
    var snapshot = try inspectConfig(t.allocator, user, project);
    defer snapshot.deinit();
    @memset(user, 0);
    @memset(project, 0);
    try t.expectEqual(@as(usize, 3), snapshot.servers.len);
    const out = try std.json.Stringify.valueAlloc(t.allocator, snapshot.servers, .{});
    defer t.allocator.free(out);
    try t.expectEqualStrings(
        "[{\"name\":\"light\",\"kind\":\"loopback\",\"enabled\":false,\"scope\":\"project_override\"}," ++
            "{\"name\":\"script\",\"kind\":\"stdio\",\"enabled\":true,\"scope\":\"user\"}," ++
            "{\"name\":\"imported\",\"kind\":\"http\",\"enabled\":true,\"scope\":\"project\"}]",
        out,
    );
}

test "owned MCP config refuses invalid overlays and oversized input" {
    const t = std.testing;
    const base = "{\"mcpServers\":{\"a-b\":{\"url\":\"http://127.0.0.1:8034/mcp\"}}}";
    try t.expectError(error.DuplicateMcpServer, inspectConfig(t.allocator, base, "{\"mcpServers\":{\"a_b\":{\"enabled\":true}}}"));
    try t.expectError(error.UnknownMcpServer, inspectConfig(t.allocator, base, "{\"mcpServers\":{\"new\":{\"enabled\":true}}}"));
    try t.expectError(error.ProjectMcpAuthNotPermitted, inspectConfig(t.allocator, base, "{\"mcpServers\":{\"a-b\":{\"url\":\"http://127.0.0.1:8034/mcp\",\"auth\":\"inert-fixture\"}}}"));
    try t.expectError(error.InvalidMcpConfig, inspectConfig(t.allocator, "{\"mcpServers\":{\"nonbase\":{\"enabled\":true}}}", null));
    const large = try t.allocator.alloc(u8, max_bytes + 1);
    defer t.allocator.free(large);
    @memset(large, ' ');
    try t.expectError(error.McpConfigTooLarge, inspectConfig(t.allocator, large, null));
    try t.expectError(error.McpConfigTooLarge, inspectConfig(t.allocator, base, large));
    var empty = try inspectConfig(t.allocator, "{\"mcpServers\":{}}", null);
    defer empty.deinit();
    try t.expectEqual(@as(usize, 0), empty.servers.len);
}

test "MCP diagnostics accept only explicit numeric loopback targets without extras" {
    try std.testing.expectEqual(@as(?u16, 8034), loopback("http://127.0.0.1:8034/mcp"));
    for ([_][]const u8{
        "http://localhost:8034/mcp",   "http://127.0.0.1:80/mcp",                 "http://127.0.0.1:01234/mcp",
        "http://127.0.0.1:8034/other", "http://127.0.0.1:8034/mcp?token=fixture", "http://127.0.0.1:8034@host/mcp",
        "https://127.0.0.1:8034/mcp",
    }) |url| try std.testing.expect(loopback(url) == null);
    var store = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer store.deinit();
    const entries = try inspect(store.allocator(),
        \\{"mcpServers":{"x":{"url":"http://127.0.0.1:8034/mcp","headers":{}},"y":{"command":"unused"}}}
    );
    try std.testing.expect(entries[0].port == null and entries[1].port == null);
    try std.testing.expectError(error.DuplicateMcpServer, inspect(store.allocator(),
        \\{"mcpServers":{"a-b":{"enabled":true},"a_b":{"enabled":false}}}
    ));
}

test "MCP exposure policy resolves exact names before ordered wildcard rules and server defaults" {
    const t = std.testing;
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const policy = try parseExposurePolicy(a, try std.json.parseFromSliceLeaky(Value, a,
        \\{"exposure":"hidden","toolExposure":{"read*":"deferred","read.*":"hidden","read.data":"direct",
        \\"say":"codemode-deferred","start*mid**end":"direct","x*y":"direct","*only":"deferred"}}
    , .{}));
    for ([_]struct { name: []const u8, mode: ExposureMode }{
        .{ .name = "read.data", .mode = .direct },
        .{ .name = "read.note", .mode = .deferred },
        .{ .name = "read", .mode = .deferred },
        .{ .name = "Read.note", .mode = .hidden },
        .{ .name = "say", .mode = .codemode },
        .{ .name = "startmidend", .mode = .direct },
        .{ .name = "start.end", .mode = .hidden },
        .{ .name = "startmidend.more", .mode = .hidden },
        .{ .name = "xy", .mode = .direct },
        .{ .name = "only", .mode = .deferred },
        .{ .name = "other", .mode = .hidden },
    }) |entry| try t.expectEqual(entry.mode, policy.modeFor(entry.name));
    const implied = try parseExposurePolicy(a, try std.json.parseFromSliceLeaky(Value, a, "{}", .{}));
    try t.expectEqual(ExposureMode.codemode, implied.modeFor("other"));
    const all = try parseExposurePolicy(a, try std.json.parseFromSliceLeaky(Value, a,
        \\{"exposure":"codemode-deferred","toolExposure":{"*":"deferred","say":"direct"}}
    , .{}));
    try t.expectEqual(ExposureMode.codemode, all.inherited);
    try t.expectEqual(ExposureMode.direct, all.modeFor("say"));
    try t.expectEqual(ExposureMode.deferred, all.modeFor("elsewhere"));
    for ([_][]const u8{
        "{\"exposure\":\"bogus\"}",
        "{\"exposure\":null}",
        "{\"toolExposure\":[]}",
        "{\"toolExposure\":{\"\":\"hidden\"}}",
        "{\"toolExposure\":{\"x?\":\"hidden\"}}",
        "{\"toolExposure\":{\"x*\":false}}",
    }) |bad| {
        const value = try std.json.parseFromSliceLeaky(Value, a, bad, .{});
        try t.expectError(error.InvalidMcpToolExposure, parseExposurePolicy(a, value));
    }
    var over: Io.Writer.Allocating = .init(a);
    defer over.deinit();
    try over.writer.writeAll("{\"toolExposure\":{");
    for (0..max_exposure_rules + 1) |i| {
        if (i != 0) try over.writer.writeByte(',');
        try over.writer.print("\"item{d}\":\"hidden\"", .{i});
    }
    try over.writer.writeAll("}}");
    try t.expectError(error.InvalidMcpToolExposure, parseExposurePolicy(a, try std.json.parseFromSliceLeaky(Value, a, over.written(), .{})));
}

test "MCP resource read requires a bounded exact opaque URN and one owned plain text value" {
    const t = std.testing;
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    try t.expect(validResourceReadUri("urn:fixture:note.v1"));
    try t.expect(validResourceReadUri("urn:Example-1:Chapter_A:Part-2"));
    var limit: [max_resource_read_uri + 1]u8 = undefined;
    @memset(&limit, 'a');
    const prefix = "urn:fixture:";
    @memcpy(limit[0..prefix.len], prefix);
    try t.expect(validResourceReadUri(limit[0..max_resource_read_uri]));
    try t.expect(!validResourceReadUri(&limit));
    for ([_][]const u8{
        "file:///fixture",
        "https://example.invalid/fixture",
        "./fixture",
        "urn:f:note",
        "urn:fixture:",
        "URN:fixture:note",
        "urn:fixture:some/path",
        "urn:fixture:some*note",
        "urn:fixture:note?q=1",
        "urn:fixture:note#part",
        "urn:fixture:%6Eote",
        "urn:fixture:note more",
    }) |uri| try t.expect(!validResourceReadUri(uri));

    const source = try a.dupe(u8,
        \\{"contents":[{"uri":"urn:fixture:note.v1","mimeType":"text/plain","text":"Owned caf\u00e9.","_meta":{"name":"not projected"}}]}
    );
    const parsed = try std.json.parseFromSliceLeaky(Value, a, source, .{});
    const original = try field((try field(parsed, "contents")).array.items[0], "text");
    const body = try decodeResourceRead(a, parsed, "urn:fixture:note.v1");
    try t.expect(body.ptr != original.string.ptr);
    @memset(source, 0);
    try t.expectEqualStrings("Owned caf\u{e9}.", body);
    const empty = try std.json.parseFromSliceLeaky(Value, a,
        \\{"contents":[{"uri":"urn:fixture:note.v1","mimeType":"text/plain","text":""}]}
    , .{});
    try t.expectEqualStrings("", try decodeResourceRead(a, empty, "urn:fixture:note.v1"));
}

test "MCP event parser consumes a single bounded reply and requires matching identity" {
    var store = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer store.deinit();
    var stream = Io.Reader.fixed(": keepalive\r\ndata: {\"jsonrpc\":\"2.0\", \"id\":2,\r\ndata: \"result\":{}}\r\n\r\n");
    _ = try eventStream(store.allocator(), &stream, 2);
    try std.testing.expectError(error.InvalidMcpResponse, response(store.allocator(),
        \\{"jsonrpc":"2.0","id":3,"result":{}}
    , 2));
}

test "MCP migration review displays only owned names and inert classifications" {
    const t = std.testing;
    const a = t.allocator;
    const raw = try a.dupe(u8,
        \\{"inputs":[{"id":"never-copy-input-label"}],"servers":{
        \\  "alpha":{"type":"stdio","command":"never-spawn-program","args":["never-copy-argument"],"env":{"PRIVATE":"never-copy-value"}},
        \\  "beta-gamma":{"type":"http","url":"https://fixture.invalid/never-copy-url","headers":{"X-Private":"never-copy-header"},"enabled":false},
        \\  "old":{"type":"sse","url":"https://fixture.invalid/sse"}
        \\}}
    );
    defer a.free(raw);
    var report = try inspectMigration(a, .vscode_json, raw,
        \\{"mcpServers":{"alpha":{"command":"fictional-already-listed"},"beta_gamma":{"url":"https://fixture.invalid/"}}}
    );
    defer report.deinit();
    @memset(raw, 'x');
    try t.expectEqual(3, report.rows.len);
    try t.expectEqualStrings("alpha", report.rows[0].name);
    try t.expectEqual(.stdio, report.rows[0].transport);
    try t.expectEqual(.same_name, report.rows[0].collision);
    try t.expect(report.rows[0].credential_fields_present);
    try t.expectEqualStrings("beta-gamma", report.rows[1].name);
    try t.expectEqual(.normalized_name, report.rows[1].collision);
    try t.expectEqual(.http, report.rows[1].transport);
    try t.expect(!report.rows[1].enabled);
    try t.expectEqual(.unsupported, report.rows[2].transport);
    const displayed = try std.json.Stringify.valueAlloc(a, report.rows, .{});
    defer a.free(displayed);
    for ([_][]const u8{ "never-copy-", "never-spawn-", "fixture.invalid", "fictional-already-listed", "PRIVATE" }) |word| {
        try t.expect(std.mem.indexOf(u8, displayed, word) == null);
    }
}

test "MCP migration patterns remain inert and conflicting names fail closed" {
    const t = std.testing;
    const a = t.allocator;
    const open_code =
        \\{"mcp":{
        \\  "local":{"type":"local","command":["invented-no-action","{env:FICTIONAL_VALUE}"]},
        \\  "remote":{"type":"remote","url":"https://fixture.invalid/resource"},
        \\  "invalid":{"type":"local","command":[]}
        \\}}
    ;
    var report = try inspectMigration(a, .opencode_json, open_code, null);
    defer report.deinit();
    try t.expectEqual(3, report.rows.len);
    try t.expect(report.rows[0].manual_values);
    try t.expectEqual(.stdio, report.rows[0].transport);
    try t.expectEqual(.http, report.rows[1].transport);
    try t.expectEqual(.unsupported, report.rows[2].transport);
    try t.expectError(error.InvalidMcpConfig, inspectMigration(a, .vscode_json, open_code, null));
    try t.expectError(error.DuplicateMcpServer, inspectMigration(a, .pi_json,
        \\{"mcpServers":{"a-b":{"command":"invented"},"a_b":{"command":"invented"}}}
    , null));
    const bigger = try a.alloc(u8, max_bytes + 1);
    defer a.free(bigger);
    @memset(bigger, ' ');
    try t.expectError(error.McpConfigTooLarge, inspectMigration(a, .pi_json, bigger, null));
}

const TemplateFixtureClient = struct {
    arena: Allocator,
    replies: []const Step,
    version: ?[]const u8 = null,
    calls: usize = 0,

    const Step = struct {
        method: []const u8,
        id: ?usize,
        cursor: ?[]const u8 = null,
        raw: []const u8 = "",
    };

    const ready: Step = .{ .method = "notifications/initialized", .id = null };
    const boot: Step = .{
        .method = "initialize",
        .id = 1,
        .raw =
        \\{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-11-25","capabilities":{"resources":{},"tools":{}},"instructions":"FICTITIOUS INERT WORDS"}}
        ,
    };

    fn post(self: *TemplateFixtureClient, id: ?usize, method: []const u8, params: anytype) !Value {
        if (self.calls == self.replies.len) return error.UnexpectedMcpFixtureRequest;
        const expected = self.replies[self.calls];
        self.calls += 1;
        if (!eq(expected.method, method) or expected.id != id) return error.UnexpectedMcpFixtureRequest;
        const cursor: ?[]const u8 = if (comptime @hasField(@TypeOf(params), "cursor")) params.cursor else null;
        if ((expected.cursor == null) != (cursor == null)) return error.UnexpectedMcpFixtureCursor;
        if (expected.cursor) |wanted| {
            if (!eq(wanted, cursor.?)) return error.UnexpectedMcpFixtureCursor;
        }
        if (id) |request_id| return response(self.arena, expected.raw, request_id);
        return .null;
    }
};

test "SDK MCP templates page only declared metadata and return exact redacted cardinality" {
    const t = std.testing;
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const Script = TemplateFixtureClient;
    var fixture = Script{ .arena = a, .replies = &.{
        Script.boot,
        Script.ready,
        .{
            .method = "resources/templates/list",
            .id = first_template_id,
            .raw =
            \\{"jsonrpc":"2.0","id":18,"result":{"resourceTemplates":[{"uriTemplate":"file:///OWNED_SYNTHETIC/{key}","name":"private one","description":"never copy me"}],"nextCursor":"owned-next"}}
            ,
        },
        .{
            .method = "resources/templates/list",
            .id = first_template_id + 1,
            .cursor = "owned-next",
            .raw =
            \\{"jsonrpc":"2.0","id":19,"result":{"resourceTemplates":[{"uriTemplate":"urn:fixture:OTHER_MARKER/{value}","name":"private two"}]}}
            ,
        },
    } };
    const report = try templateInventory(&fixture);
    try t.expectEqualDeep(ResourceTemplateSummary{ .advertised = true, .count = 2, .pages = 2 }, report);
    try t.expectEqual(fixture.replies.len, fixture.calls);
    try t.expectEqualStrings(protocol, fixture.version.?);
    const redacted = try std.json.Stringify.valueAlloc(a, report, .{});
    try t.expectEqualStrings("{\"advertised\":true,\"count\":2,\"pages\":2}", redacted);

    var absent = Script{ .arena = a, .replies = &.{
        .{
            .method = "initialize",
            .id = 1,
            .raw = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{\"tools\":{}}}}",
        },
        Script.ready,
    } };
    try t.expectEqualDeep(ResourceTemplateSummary{}, try templateInventory(&absent));
    try t.expectEqual(absent.replies.len, absent.calls);
}

test "SDK MCP templates reject duplicate identities replayed cursors and invalid RPC IDs" {
    const t = std.testing;
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const Script = TemplateFixtureClient;
    const first: Script.Step = .{
        .method = "resources/templates/list",
        .id = first_template_id,
        .raw = "{\"jsonrpc\":\"2.0\",\"id\":18,\"result\":{\"resourceTemplates\":[{\"uriTemplate\":\"urn:fixture:{x}\",\"name\":\"alias\"}],\"nextCursor\":\"again\"}}",
    };
    const cases = [_]struct { reason: anyerror, last: []const u8 }{
        .{
            .reason = error.DuplicateMcpTemplate,
            .last = "{\"jsonrpc\":\"2.0\",\"id\":19,\"result\":{\"resourceTemplates\":[{\"uriTemplate\":\"urn:fixture:{x}\",\"name\":\"different label\"}]}}",
        },
        .{
            .reason = error.InvalidMcpCursor,
            .last = "{\"jsonrpc\":\"2.0\",\"id\":19,\"result\":{\"resourceTemplates\":[],\"nextCursor\":\"again\"}}",
        },
        .{
            .reason = error.InvalidMcpResponse,
            .last = "{\"jsonrpc\":\"2.0\",\"id\":18,\"result\":{\"resourceTemplates\":[]}}",
        },
        .{
            .reason = error.InvalidMcpTemplates,
            .last = "{\"jsonrpc\":\"2.0\",\"id\":19,\"result\":{\"resourceTemplates\":[{\"uriTemplate\":false,\"name\":\"not a template\"}]}}",
        },
        .{
            .reason = error.McpRemoteFailure,
            .last = "{\"jsonrpc\":\"2.0\",\"id\":19,\"error\":{\"code\":-32601,\"message\":\"do not display\"}}",
        },
    };
    for (cases) |case| {
        const steps = [_]Script.Step{
            Script.boot,
            Script.ready,
            first,
            .{ .method = "resources/templates/list", .id = first_template_id + 1, .cursor = "again", .raw = case.last },
        };
        var fixture = Script{ .arena = a, .replies = &steps };
        try t.expectError(case.reason, templateInventory(&fixture));
        try t.expectEqual(steps.len, fixture.calls);
    }
}

test "SDK MCP template limits fail closed without a partial count" {
    const t = std.testing;
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const Script = TemplateFixtureClient;
    var steps: [max_pages + 2]Script.Step = undefined;
    steps[0] = Script.boot;
    steps[1] = Script.ready;
    var cursor: ?[]const u8 = null;
    for (0..max_pages) |index| {
        const next = try std.fmt.allocPrint(a, "fixture-{d}", .{index});
        const id = first_template_id + index;
        const raw = try std.json.Stringify.valueAlloc(a, .{
            .jsonrpc = "2.0",
            .id = id,
            .result = .{ .resourceTemplates = @as([]const Value, &.{}), .nextCursor = next },
        }, .{});
        steps[index + 2] = .{ .method = "resources/templates/list", .id = id, .cursor = cursor, .raw = raw };
        cursor = next;
    }
    var endless = Script{ .arena = a, .replies = &steps };
    try t.expectError(error.TooManyMcpPages, templateInventory(&endless));
    try t.expectEqual(steps.len, endless.calls);

    const overflow = [_]?u8{null} ** (max_resources + 1);
    const raw = try std.json.Stringify.valueAlloc(a, .{
        .jsonrpc = "2.0",
        .id = @as(usize, first_template_id),
        .result = .{ .resourceTemplates = &overflow },
    }, .{});
    var oversized = Script{ .arena = a, .replies = &.{
        Script.boot,
        Script.ready,
        .{ .method = "resources/templates/list", .id = first_template_id, .raw = raw },
    } };
    try t.expectError(error.InvalidMcpTemplates, templateInventory(&oversized));
    try t.expectEqual(oversized.replies.len, oversized.calls);
}

test "SDK MCP template admission fails before I/O for anything except an explicit matching numeric target" {
    const t = std.testing;
    const base = "{\"mcpServers\":{\"owned\":{\"url\":\"http://127.0.0.1:8034/mcp\"}}}";
    const denied = [_]ResourceTemplateProbe{
        .{ .configuration = base, .name = "wrong", .port = 8034 },
        .{ .configuration = base, .name = "owned", .port = 8035 },
        .{ .configuration = base, .name = "owned", .port = 2 },
        .{ .configuration = "{\"mcpServers\":{\"owned\":{\"url\":\"http://127.0.0.1:8034/mcp\",\"enabled\":false}}}", .name = "owned", .port = 8034 },
        .{ .configuration = "{\"mcpServers\":{\"owned\":{\"url\":\"http://127.0.0.1:8034/mcp\",\"auth\":\"never sent\"}}}", .name = "owned", .port = 8034 },
        .{ .configuration = "{\"mcpServers\":{\"owned\":{\"url\":\"http://example.invalid:8034/mcp\"}}}", .name = "owned", .port = 8034 },
        .{ .configuration = "{\"mcpServers\":{\"owned\":{\"url\":\"http://127.0.0.1:8034/not-mcp\"}}}", .name = "owned", .port = 8034 },
        .{ .configuration = "{\"mcpServers\":{\"owned\":{\"command\":\"never execute\"}}}", .name = "owned", .port = 8034 },
    };
    for (denied) |target| try t.expectError(error.McpProbeNotPermitted, summarizeResourceTemplates(t.allocator, Io.failing, target));
}

test "SDK MCP stateless template exchanges refuse session metadata in any response" {
    const t = std.testing;
    const Head = std.http.Client.Response.Head;
    try requireStatelessTemplateResponse(try Head.parse("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n"));
    try t.expectError(error.McpTemplateSessionNotPermitted, requireStatelessTemplateResponse(try Head.parse(
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nMcp-Session-Id: fictional-marker\r\n\r\n",
    )));
    try t.expectError(error.McpTemplateSessionNotPermitted, requireStatelessTemplateResponse(try Head.parse(
        "HTTP/1.1 202 Accepted\r\nContent-Length: 0\r\nmCp-sEsSiOn-iD: fictional-marker\r\n\r\n",
    )));
}
