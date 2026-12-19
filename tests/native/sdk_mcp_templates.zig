//! Synthetic, in-process receipt for the public SDK's stateless MCP probe.
const std = @import("std");
const Case = @import("case.zig");
const Endpoint = @import("loopback.zig");
const sdk = @import("pi_zig").sdk;
const Io = std.Io;
const net = Io.net;
const t = std.testing;

pub const cases = .{
    .{ "test_sdk_mcp_template_summary_pages_only_owned_http_metadata", paginated },
    .{ "test_sdk_mcp_template_summary_refuses_session_redirect_and_replay", refused },
};

const host = "127.0.0.1";
const ipv4 = [4]u8{ 127, 0, 0, 1 };
const protocol = "2025-11-25";
const negotiated = "2025-06-18";
const cursor = "OWNED_CURSOR";
const auth_marker = "FICTIONAL_HEADER_NOT_FOR_TRANSPORT";
const spawn_marker = "fixture-only-never-spawn";
const session_marker = "FIXTURE_SESSION_NOT_FOR_TRANSPORT";
const mixed_session = "mCp-SeSsIoN-iD: " ++ session_marker ++ "\r\n";

const boot: Endpoint.Reply = .{
    .body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"" ++ negotiated ++
        "\",\"capabilities\":{\"tools\":{},\"resources\":{\"subscribe\":true,\"listChanged\":true}},\"instructions\":\"INERT_FIXTURE_HINT\"}}",
};
const ready: Endpoint.Reply = .{ .status = 202, .body = "" };
const first: Endpoint.Reply = .{
    .content_type = "text/event-stream; charset=utf-8",
    .body = "data: {\"jsonrpc\":\"2.0\",\"id\":18,\"result\":{\"resourceTemplates\":[" ++
        "{\"uriTemplate\":\"file:///SDK_FIXTURE_NO_READ/{item}\",\"name\":\"NAME_ONE\",\"description\":\"INERT_DESCRIPTION\"}," ++
        "{\"uriTemplate\":\"urn:fixture:second/{value}\",\"name\":\"NAME_TWO\"}]," ++
        "\"nextCursor\":\"" ++ cursor ++ "\"}}\r\n\r\n",
};
const last: Endpoint.Reply = .{
    .body = "{\"jsonrpc\":\"2.0\",\"id\":19,\"result\":{\"resourceTemplates\":[" ++
        "{\"uriTemplate\":\"urn:fixture:last/{key}\",\"name\":\"NAME_THREE\",\"mimeType\":\"text/plain\"}]}}",
};

const requests = [_]struct { method: []const u8, id: ?i64 }{
    .{ .method = "initialize", .id = 1 },
    .{ .method = "notifications/initialized", .id = null },
    .{ .method = "resources/templates/list", .id = 18 },
    .{ .method = "resources/templates/list", .id = 19 },
};

fn target(ctx: *Case, base: []const u8, pin: net.IpAddress) !sdk.McpResourceTemplateProbe {
    if (pin != .ip4 or !std.mem.eql(u8, &pin.ip4.bytes, &ipv4) or pin.ip4.port < 1024)
        return error.ExpectedOwnedHighLoopbackPort;
    try t.expectEqualStrings(try std.fmt.allocPrint(ctx.a, "http://" ++ host ++ ":{d}/", .{pin.ip4.port}), base);
    const url = try std.mem.concat(ctx.a, u8, &.{ base, "mcp" });
    return .{
        .name = "fixture",
        .port = pin.ip4.port,
        .configuration = try std.json.Stringify.valueAlloc(ctx.a, .{ .mcpServers = .{
            .fixture = .{ .url = url, .enabled = true },
            .inert_command = .{ .command = spawn_marker, .env = .{ .FIXTURE_TOKEN = auth_marker } },
            .inert_headers = .{ .url = url, .headers = .{ .Authorization = auth_marker, .Cookie = auth_marker } },
        } }, .{}),
    };
}

fn expectRequests(ctx: *Case, capture: []const Endpoint.Request, count: usize, port: u16) !void {
    try t.expectEqual(count, capture.len);
    const authority = try std.fmt.allocPrint(ctx.a, host ++ ":{d}", .{port});
    for (capture, requests[0..count], 0..) |row, wanted, index| {
        // The owned listener only records POST. The control GET used by
        // Endpoint.finish is out-of-band and never enters these captures.
        try t.expectEqualStrings("/mcp", row.target);
        try t.expectEqualStrings(authority, row.header("Host") orelse return error.MissingFixtureHost);
        try t.expect(std.ascii.eqlIgnoreCase("close", row.header("Connection") orelse return error.MissingFixtureConnection));
        try t.expectEqualStrings("application/json", row.header("Content-Type") orelse return error.MissingFixtureMediaType);
        try t.expectEqualStrings("application/json, text/event-stream", row.header("Accept") orelse return error.MissingFixtureAccept);
        if (index == 0) {
            try t.expect(row.header("MCP-Protocol-Version") == null);
        } else {
            try t.expectEqualStrings(negotiated, row.header("MCP-Protocol-Version") orelse return error.MissingFixtureVersion);
        }
        for (row.headers, 0..) |header, j| {
            const allowed = [_][]const u8{ "Host", "User-Agent", "Connection", "Content-Length", "Content-Type", "Accept", "MCP-Protocol-Version" };
            for (allowed) |name| {
                if (std.ascii.eqlIgnoreCase(header.name, name)) break;
            } else return error.UnexpectedSdkRequestHeader;
            for (row.headers[0..j]) |previous| {
                if (std.ascii.eqlIgnoreCase(header.name, previous.name)) return error.DuplicateSdkRequestHeader;
            }
        }
        for ([_][]const u8{ auth_marker, spawn_marker, session_marker }) |marker|
            try Case.absent(row.bytes, marker);
        try t.expect(row.body == .object);
        try t.expectEqual(@as(usize, if (wanted.id == null) 3 else 4), row.body.object.count());
        try t.expectEqualStrings("2.0", try Case.text(row.body, "jsonrpc"));
        try t.expectEqualStrings(wanted.method, try Case.text(row.body, "method"));
        if (wanted.id) |id| {
            try t.expectEqual(id, try Case.number(row.body, "id"));
        } else try t.expect(row.body.object.get("id") == null);

        const params = try Case.field(row.body, "params");
        try t.expect(params == .object);
        switch (index) {
            0 => {
                try t.expectEqual(@as(usize, 3), params.object.count());
                try t.expectEqualStrings(protocol, try Case.text(params, "protocolVersion"));
                const capabilities = try Case.field(params, "capabilities");
                try t.expect(capabilities == .object and capabilities.object.count() == 0);
                const client = try Case.field(params, "clientInfo");
                try t.expect(client == .object and client.object.count() == 2);
                try t.expectEqualStrings("pi-zig", try Case.text(client, "name"));
                try t.expect((try Case.text(client, "version")).len != 0);
            },
            1, 2 => try t.expectEqual(@as(usize, 0), params.object.count()),
            3 => {
                try t.expectEqual(@as(usize, 1), params.object.count());
                try t.expectEqualStrings(cursor, try Case.text(params, "cursor"));
            },
            else => unreachable,
        }
    }
}

fn paginated(ctx: *Case) !void {
    var endpoint: Endpoint = undefined;
    const base = try endpoint.create(ctx, &.{ boot, ready, first, last });
    defer endpoint.destroy();
    const chosen = try target(ctx, base, endpoint.server.socket.address);
    var guard: Transport = undefined;
    try guard.init(ctx.io, endpoint.server.socket.address, requests.len);
    defer guard.deinit();
    const report = try sdk.summarizeMcpResourceTemplates(ctx.a, guard.io(), chosen);
    try expectRequests(ctx, try endpoint.finish(), requests.len, chosen.port);
    try guard.expectExact();
    try t.expectEqualDeep(sdk.McpResourceTemplateSummary{ .advertised = true, .count = 3, .pages = 2 }, report);
    const rendered = try std.json.Stringify.valueAlloc(ctx.a, report, .{});
    try t.expectEqualStrings("{\"advertised\":true,\"count\":3,\"pages\":2}", rendered);
}

fn refused(ctx: *Case) !void {
    var session_on_boot = boot;
    session_on_boot.extra_headers = mixed_session;
    var session_on_page = first;
    session_on_page.extra_headers = mixed_session;
    const redirect: Endpoint.Reply = .{ .status = 307, .extra_headers = "Location: /owned-must-not-follow\r\n", .body = "" };
    const retryable: Endpoint.Reply = .{ .status = 503, .extra_headers = "Retry-After: 0\r\n", .body = "{}" };
    const checks = [_]struct { replies: []const Endpoint.Reply, count: usize, err: anyerror }{
        .{ .replies = &.{ session_on_boot, ready, first, last }, .count = 1, .err = error.McpTemplateSessionNotPermitted },
        .{ .replies = &.{ boot, ready, session_on_page, last }, .count = 3, .err = error.McpTemplateSessionNotPermitted },
        .{ .replies = &.{ boot, ready, first, redirect, last }, .count = 4, .err = error.InvalidMcpResponse },
        .{ .replies = &.{ boot, ready, first, retryable, last }, .count = 4, .err = error.InvalidMcpResponse },
    };
    for (checks) |check| {
        var endpoint: Endpoint = undefined;
        const base = try endpoint.create(ctx, check.replies);
        defer endpoint.destroy();
        const chosen = try target(ctx, base, endpoint.server.socket.address);
        var guard: Transport = undefined;
        try guard.init(ctx.io, endpoint.server.socket.address, check.count);
        defer guard.deinit();
        const outcome = sdk.summarizeMcpResourceTemplates(ctx.a, guard.io(), chosen);
        try expectRequests(ctx, try endpoint.finish(), check.count, chosen.port);
        try guard.expectExact();
        try t.expectError(check.err, outcome);
    }
}

// The CLI runner owns one case at a time. Lease a recorder for the complete
// SDK call, whose probe joins all client I/O before returning. The server and
// its finish sentinel retain their independent, ordinary fixture I/O.
const Transport = struct {
    var active: std.atomic.Value(usize) = .init(0);

    base: Io,
    table: Io.VTable,
    pin: net.IpAddress,
    limit: u32,
    resolutions: std.atomic.Value(u32) = .init(0),
    connections: std.atomic.Value(u32) = .init(0),
    denied: std.atomic.Value(u32) = .init(0),

    fn init(self: *Transport, base: Io, pin: net.IpAddress, limit: usize) !void {
        if (pin != .ip4 or !std.mem.eql(u8, &pin.ip4.bytes, &ipv4) or pin.ip4.port < 1024 or limit == 0 or limit > requests.len)
            return error.InvalidFixtureTransport;
        self.* = .{ .base = base, .table = Io.failing.vtable.*, .pin = pin, .limit = @intCast(limit) };
        // Allow the real scheduler, clock and operations on connected
        // sockets. Everything else remains a failing I/O capability.
        inline for (.{
            "crashHandler",         "async",           "concurrent",      "await",                 "cancel",
            "groupAsync",           "groupConcurrent", "groupAwait",      "groupCancel",           "recancel",
            "swapCancelProtection", "checkCancel",     "futexWait",       "futexWaitUncancelable", "futexWake",
            "now",                  "sleep",           "clockResolution", "netRead",               "netWrite",
            "netClose",             "netShutdown",
        }) |name| @field(self.table, name) = @field(base.vtable.*, name);
        self.table.netLookup = lookup;
        self.table.netConnectIp = connect;
        self.table.netConnectUnix = unexpectedUnix;
        self.table.dirOpenFile = unexpectedFile;
        self.table.dirOpenDir = unexpectedDir;
        self.table.dirStatFile = unexpectedStat;
        self.table.processSpawn = unexpectedSpawn;
        self.table.processSpawnPath = unexpectedSpawnPath;
        self.table.processReplace = unexpectedReplace;
        self.table.processReplacePath = unexpectedReplacePath;
        if (active.cmpxchgStrong(0, @intFromPtr(self), .acq_rel, .acquire) != null)
            return error.FixtureTransportBusy;
    }

    fn io(self: *const Transport) Io {
        return .{ .userdata = self.base.userdata, .vtable = &self.table };
    }

    fn deinit(self: *Transport) void {
        const previous = active.swap(0, .acq_rel);
        std.debug.assert(previous == @intFromPtr(self));
    }

    fn current() *Transport {
        const addr = active.load(.acquire);
        std.debug.assert(addr != 0);
        return @ptrFromInt(addr);
    }

    fn expectExact(self: *const Transport) !void {
        try t.expectEqual(self.limit, self.resolutions.load(.monotonic));
        try t.expectEqual(self.limit, self.connections.load(.monotonic));
        try t.expectEqual(@as(u32, 0), self.denied.load(.monotonic));
    }

    fn markDenied() void {
        _ = current().denied.fetchAdd(1, .monotonic);
    }

    fn lookup(userdata: ?*anyopaque, name: net.HostName, out: *Io.Queue(net.HostName.LookupResult), options: net.HostName.LookupOptions) net.HostName.LookupError!void {
        const self = current();
        defer out.close(self.base);
        if (userdata != self.base.userdata or !Case.eql(name.bytes, host) or options.port != self.pin.ip4.port or
            options.family == .ip6 or self.resolutions.fetchAdd(1, .monotonic) >= self.limit)
        {
            markDenied();
            return error.UnknownHostName;
        }
        // The exact numeric spelling maps directly; no system DNS, hosts
        // file, proxy or lookup is consulted by this transport fixture.
        out.putAll(self.base, &.{ .{ .address = self.pin }, .{ .canonical_name = .{ .bytes = host } } }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Closed => unreachable,
        };
    }

    fn connect(userdata: ?*anyopaque, address: *const net.IpAddress, options: net.IpAddress.ConnectOptions) net.IpAddress.ConnectError!net.Socket {
        const self = current();
        if (userdata != self.base.userdata or address.* != .ip4 or
            !std.mem.eql(u8, &address.ip4.bytes, &ipv4) or address.ip4.port != self.pin.ip4.port or
            options.mode != .stream or (options.protocol != null and options.protocol.? != .tcp) or
            self.connections.fetchAdd(1, .monotonic) >= self.limit)
        {
            markDenied();
            return error.AccessDenied;
        }
        return self.base.vtable.netConnectIp(userdata, address, options);
    }

    fn unexpectedUnix(_: ?*anyopaque, _: *const net.UnixAddress) net.UnixAddress.ConnectError!net.Socket.Handle {
        markDenied();
        return error.NetworkDown;
    }

    fn unexpectedFile(_: ?*anyopaque, _: Io.Dir, _: []const u8, _: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
        markDenied();
        return error.FileNotFound;
    }

    fn unexpectedDir(_: ?*anyopaque, _: Io.Dir, _: []const u8, _: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
        markDenied();
        return error.FileNotFound;
    }

    fn unexpectedStat(_: ?*anyopaque, _: Io.Dir, _: []const u8, _: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
        markDenied();
        return error.FileNotFound;
    }

    fn unexpectedSpawn(_: ?*anyopaque, _: std.process.SpawnOptions) std.process.SpawnError!std.process.Child {
        markDenied();
        return error.OperationUnsupported;
    }

    fn unexpectedSpawnPath(_: ?*anyopaque, _: Io.Dir, _: std.process.SpawnOptions) std.process.SpawnError!std.process.Child {
        markDenied();
        return error.OperationUnsupported;
    }

    fn unexpectedReplace(_: ?*anyopaque, _: std.process.ReplaceOptions) std.process.ReplaceError {
        markDenied();
        return error.OperationUnsupported;
    }

    fn unexpectedReplacePath(_: ?*anyopaque, _: Io.Dir, _: std.process.ReplaceOptions) std.process.ReplaceError {
        markDenied();
        return error.OperationUnsupported;
    }
};
