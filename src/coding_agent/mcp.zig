//! Explicit, read-only MCP diagnostics. No subprocesses, model tools,
//! resource reads, credential expansion, external hosts or redirects.
//! Streamable HTTP subset: https://modelcontextprotocol.io/specification/2025-11-25/basic/transports
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const wire = @import("../ai/wire.zig");
const render = @import("../tui/render.zig");

const max_bytes = 256 * 1024;
const max_tools = 256;
const max_pages = 8;
const protocol = "2025-11-25";
const Kind = enum { stdio, http, loopback, override };
const Server = struct { name: []const u8, enabled: bool, kind: Kind, port: ?u16 = null };
const Probe = struct { name: []const u8, port: u16, protocolVersion: []const u8, tools: []const []const u8 };

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn valid(s: []const u8, tool: bool) bool {
    if (s.len == 0 or s.len > 128) return false;
    for (s) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-' and !(tool and ch == '.')) return false;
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
            var plain = true;
            var fields = v.object.iterator();
            while (fields.next()) |kv| {
                const key = kv.key_ptr.*;
                if (!eq(key, "url") and !eq(key, "enabled") and !eq(key, "description")) plain = false;
            }
            if (plain) {
                if (loopback(url.string)) |port| {
                    info.kind = .loopback;
                    info.port = port;
                }
            }
        } else if (!v.object.contains("enabled")) return error.InvalidMcpConfig;
        try servers.append(a, info);
    }
    return servers.items;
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

const Client = struct {
    arena: Allocator,
    io: Io,
    url: []const u8,
    version: ?[]const u8 = null,
    session: ?[]const u8 = null,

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
        // destination is compiled from a CLI-confirmed numeric port only.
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
        const status = @intFromEnum(res.head.status);
        if (id == null) {
            if (status != 202 or (res.head.content_length orelse 0) != 0) return error.InvalidMcpNotification;
            return .null;
        }
        if (status != 200 or res.head.content_encoding != .identity) return error.InvalidMcpResponse;
        if ((res.head.content_length orelse 0) > max_bytes) return error.McpResponseTooLarge;
        if (self.version == null) {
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

    fn list(self: *Client) ![]const []const u8 {
        const a = self.arena;
        const init = try self.post(1, "initialize", .{
            .protocolVersion = protocol,
            .capabilities = struct {}{},
            .clientInfo = .{ .name = "pi-zig", .version = @import("../config.zig").version },
        });
        const ver = try field(init, "protocolVersion");
        if (ver != .string or !(eq(ver.string, protocol) or eq(ver.string, "2025-06-18") or eq(ver.string, "2025-03-26"))) return error.UnsupportedMcpVersion;
        self.version = ver.string;
        const capabilities = try field(init, "capabilities");
        if (capabilities != .object) return error.InvalidMcpResponse;
        _ = try self.post(null, "notifications/initialized", struct {}{});
        if (!capabilities.object.contains("tools")) return &.{};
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

const Task = struct {
    client: Client,
    done: Io.Event = .unset,
    fn work(self: *Task) anyerror![]const []const u8 {
        defer self.done.set(self.client.io);
        return self.client.list();
    }
};

fn probe(a: Allocator, io: Io, server: Server, port: u16) !Probe {
    if (!server.enabled or server.port == null or server.port.? != port) return error.McpProbeNotPermitted;
    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/mcp", .{port});
    var task = Task{ .client = .{ .arena = a, .io = io, .url = url } };
    const timeout: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };
    const until = timeout.toDeadline(io);
    var future = try io.concurrent(Task.work, .{&task});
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
    const tools = try future.await(io);
    return .{ .name = server.name, .port = port, .protocolVersion = task.client.version.?, .tools = tools };
}

fn print(a: Allocator, io: Io, json: bool, value: anytype, line: []const u8) !void {
    if (json) {
        try render.writeAll(io, try std.json.Stringify.valueAlloc(a, value, .{}));
        try render.writeAll(io, "\n");
    } else try render.printLine(io, line);
}

/// No automatic connections. Even a matching mcp.json entry requires both
/// an explicit server name and an independently pinned high-numbered port.
pub fn run(gpa: Allocator, io: Io, agent_dir: ?[]const u8, args: []const []const u8, offline: bool) !void {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    if (args.len == 0 or !eq(args[0], "list")) return error.ExpectedMcpList;
    var explicit: ?[]const u8 = null;
    var name: ?[]const u8 = null;
    var port: ?u16 = null;
    var json = false;
    var local_only = offline;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const flag = args[i];
        if (eq(flag, "--json")) {
            json = true;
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
        } else if (eq(flag, "--probe") and name == null and valid(args[i], false)) {
            name = args[i];
        } else if (eq(flag, "--port") and port == null) {
            port = try portNumber(args[i]);
        } else return error.InvalidMcpArguments;
    }
    if ((port == null) != (name == null) or (port != null and explicit == null)) return error.InvalidMcpArguments;
    if (port != null and local_only) return error.McpProbeDisabled;
    const path = explicit orelse try std.fs.path.join(a, &.{ agent_dir orelse return error.NoAgentDir, "mcp.json" });
    const stat = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => if (explicit == null) {
            if (!json) try render.printLine(io, "No user MCP configuration.");
            return;
        } else return err,
        else => return err,
    };
    if (stat.kind != .file) return error.InvalidMcpConfig;
    const servers = try inspect(a, try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_bytes)));
    for (servers) |entry| {
        if (name) |which| {
            if (!eq(which, entry.name)) continue;
            const report = try probe(a, io, entry, port.?);
            const text = try std.fmt.allocPrint(a, "{s}  MCP {s}  {d} tool(s)", .{ entry.name, report.protocolVersion, report.tools.len });
            try print(a, io, json, report, text);
            if (!json) for (report.tools) |tool| try render.printLine(io, tool);
            return;
        }
        const text = try std.fmt.allocPrint(a, "{s}\t{s}\t{s}\t(not connected)", .{ entry.name, @tagName(entry.kind), if (entry.enabled) "enabled" else "disabled" });
        try print(a, io, json, entry, text);
    }
    if (name != null) return error.UnknownMcpServer;
    if (servers.len == 0 and !json) try render.printLine(io, "No configured MCP servers.");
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

test "MCP event parser consumes a single bounded reply and requires matching identity" {
    var store = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer store.deinit();
    var stream = Io.Reader.fixed(": keepalive\r\ndata: {\"jsonrpc\":\"2.0\", \"id\":2,\r\ndata: \"result\":{}}\r\n\r\n");
    _ = try eventStream(store.allocator(), &stream, 2);
    try std.testing.expectError(error.InvalidMcpResponse, response(store.allocator(),
        \\{"jsonrpc":"2.0","id":3,"result":{}}
    , 2));
}
