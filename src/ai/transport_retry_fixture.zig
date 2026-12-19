const std = @import("std");
const transport = @import("transport.zig");
const ai = @import("root.zig");
const Io = std.Io;
const t = std.testing;
const net = Io.net;

const payload = "{\"input\":\"synthetic transport fixture\"}";
const key_headers = [_]std.http.Header{.{ .name = "authorization", .value = "Bearer test-key" }};
const ok: Reply = .{ .body = "{\"ok\":true}" };
const busy: Reply = .{ .status = 503 };
const zero_after: Reply = .{ .status = 429, .extra_headers = "Retry-After: 0\r\n" };

const Reply = struct {
    status: u16 = 200,
    media: []const u8 = "application/json",
    extra_headers: []const u8 = "",
    body: []const u8 = "",
};

const Fixture = struct {
    io: Io,
    server: net.Server,
    replies: []const Reply,
    requests: std.atomic.Value(usize) = .init(0),
    first_written: Io.Event = .unset,
    worker: ?Io.Future(anyerror!void) = null,

    fn start(self: *Fixture, replies: []const Reply) ![]u8 {
        const io = t.io;
        const address = try net.IpAddress.parse("127.0.0.1", 0);
        self.* = .{
            .io = io,
            .server = try address.listen(io, .{ .reuse_address = false }),
            .replies = replies,
        };
        errdefer self.deinit();
        const port = self.server.socket.address.getPort();
        if (port == 0) return error.MissingFixturePort;
        const url = try std.fmt.allocPrint(t.allocator, "http://127.0.0.1:{d}/retry-test", .{port});
        errdefer t.allocator.free(url);
        self.worker = try io.concurrent(Fixture.serve, .{self});
        return url;
    }

    fn deinit(self: *Fixture) void {
        if (self.worker) |*worker| worker.cancel(self.io) catch {};
        self.server.deinit(self.io);
    }

    fn count(self: *Fixture) usize {
        return self.requests.load(.acquire);
    }

    fn serve(self: *Fixture) anyerror!void {
        while (self.count() < 8) {
            const peer = try self.server.accept(self.io);
            defer peer.close(self.io);
            try self.respond(peer);
        }
    }

    fn respond(self: *Fixture, peer: net.Stream) !void {
        var read_buf: [4096]u8 = undefined;
        var reading = peer.reader(self.io, &read_buf);
        const line = try reading.interface.takeDelimiterInclusive('\n');
        if (!std.mem.eql(u8, std.mem.trimEnd(u8, line, "\r\n"), "POST /retry-test HTTP/1.1"))
            return error.UnexpectedFixtureTarget;
        var size: ?usize = null;
        var authorized = false;
        for (0..64) |_| {
            const header = std.mem.trimEnd(u8, try reading.interface.takeDelimiterInclusive('\n'), "\r\n");
            if (header.len == 0) break;
            const colon = std.mem.indexOfScalar(u8, header, ':') orelse return error.UnexpectedFixtureHeader;
            const name = header[0..colon];
            const value = std.mem.trim(u8, header[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(name, "content-length")) size = try std.fmt.parseInt(usize, value, 10);
            if (std.ascii.eqlIgnoreCase(name, "authorization")) authorized = std.mem.eql(u8, value, "Bearer test-key");
        } else return error.FixtureTooManyHeaders;
        if (!authorized or (size orelse return error.UnexpectedFixtureRequest) != payload.len)
            return error.UnexpectedFixtureRequest;
        const bytes = try reading.interface.take(payload.len);
        if (!std.mem.eql(u8, bytes, payload)) return error.UnexpectedFixturePayload;

        const idx = self.requests.fetchAdd(1, .acq_rel);
        const reply = if (idx < self.replies.len) self.replies[idx] else Reply{ .status = 500 };
        var write_buf: [4096]u8 = undefined;
        var writing = peer.writer(self.io, &write_buf);
        try writing.interface.print(
            "HTTP/1.1 {d} Fixture\r\nConnection: close\r\nContent-Type: {s}\r\nContent-Length: {d}\r\n{s}\r\n",
            .{ reply.status, reply.media, reply.body.len, reply.extra_headers },
        );
        try writing.interface.writeAll(reply.body);
        try writing.interface.flush();
        if (idx == 0) self.first_written.set(self.io);
    }
};

fn request(url: []const u8, options: transport.RequestOptions) anyerror![]u8 {
    var body = payload.*;
    return transport.postWithOptions(t.allocator, t.io, url, &body, &key_headers, options);
}

fn policy(count: usize, cap: usize) transport.RequestOptions {
    return .{
        .http_idle_timeout_ms = 1800,
        .provider_retry = .{ .max_retries = count, .max_retry_delay_ms = cap },
        .replay_admission = .no_tool_effects,
    };
}

test "provider HTTP retries require both explicit budget and effect-free admission" {
    const trials = [_]struct { options: transport.RequestOptions, expected: anyerror, hits: usize }{
        .{ .options = policy(0, 60_000), .expected = error.ProviderUnavailable, .hits = 1 },
        .{ .options = .{ .http_idle_timeout_ms = 1800, .provider_retry = .{ .max_retries = 2 } }, .expected = error.ProviderUnavailable, .hits = 1 },
        .{ .options = policy(6, 60_000), .expected = error.InvalidProviderRetryPolicy, .hits = 0 },
    };
    for (trials) |row| {
        var f: Fixture = undefined;
        const url = try f.start(&.{ busy, ok });
        defer t.allocator.free(url);
        defer f.deinit();
        try t.expectError(row.expected, request(url, row.options));
        try t.expectEqual(row.hits, f.count());
    }

    var f: Fixture = undefined;
    const url = try f.start(&.{ busy, zero_after, ok });
    defer t.allocator.free(url);
    defer f.deinit();
    const answer = try request(url, policy(2, 60_000));
    defer t.allocator.free(answer);
    try t.expectEqualStrings(ok.body, answer);
    try t.expectEqual(@as(usize, 3), f.count());
}

test "provider HTTP Retry-After never shortens or guesses a server cooldown" {
    const headers = [_][]const u8{
        "Retry-After: 1\r\n",
        "Retry-After: 1.0\r\n",
        "Retry-After: Thu, 19 Dec 2030 00:00:00 GMT\r\n",
        "Retry-After: 0\r\nretry-after: 0\r\n",
        "Retry-After: 99999999999999999999999\r\n",
    };
    for (headers) |value| {
        var f: Fixture = undefined;
        const url = try f.start(&.{ .{ .status = 429, .extra_headers = value }, ok });
        defer t.allocator.free(url);
        defer f.deinit();
        try t.expectError(error.ProviderRetryAfter, request(url, policy(1, 50)));
        try t.expectEqual(@as(usize, 1), f.count());
    }
    {
        var f: Fixture = undefined;
        const url = try f.start(&.{ .{ .status = 503, .extra_headers = "Retry-After: 301\r\n" }, ok });
        defer t.allocator.free(url);
        defer f.deinit();
        try t.expectError(error.ProviderRetryAfter, request(url, policy(1, 0)));
        try t.expectEqual(@as(usize, 1), f.count());
    }
    {
        var f: Fixture = undefined;
        const url = try f.start(&.{ .{ .status = 503, .extra_headers = "Retry-After: 1\r\n" }, ok });
        defer t.allocator.free(url);
        defer f.deinit();
        const before = Io.Timestamp.now(t.io, .awake);
        const answer = try request(url, policy(1, 0));
        defer t.allocator.free(answer);
        const elapsed = before.durationTo(Io.Timestamp.now(t.io, .awake));
        try t.expect(elapsed.toNanoseconds() >= 900 * std.time.ns_per_ms);
        try t.expectEqualStrings(ok.body, answer);
        try t.expectEqual(@as(usize, 2), f.count());
    }
}

test "provider HTTP exhaustion cannot fall back into legacy transient retry errors" {
    var f: Fixture = undefined;
    const url = try f.start(&.{ zero_after, busy, ok });
    defer t.allocator.free(url);
    defer f.deinit();
    try t.expectError(error.ProviderTransportRetryExhausted, request(url, policy(1, 60_000)));
    try t.expectEqual(@as(usize, 2), f.count());
}

test "provider HTTP retry waits are cancellable without another request" {
    var f: Fixture = undefined;
    const url = try f.start(&.{ .{ .status = 429, .extra_headers = "Retry-After: 5\r\n" }, ok });
    defer t.allocator.free(url);
    defer f.deinit();

    var future = try t.io.concurrent(request, .{ url, policy(1, 6000) });
    var joined = false;
    defer if (!joined) {
        if (future.cancel(t.io)) |answer| t.allocator.free(answer) else |_| {}
    };
    try f.first_written.waitTimeout(t.io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(1800) } });
    try t.io.sleep(.fromMilliseconds(45), .awake);
    const result = future.cancel(t.io);
    joined = true;
    try t.expectError(error.Canceled, result);
    try t.expectEqual(@as(usize, 1), f.count());
}

test "provider HTTP retry never replays terminal denial or a response after visible output" {
    const trials = [_]struct { reply: Reply, err: anyerror }{
        .{ .reply = .{ .status = 401, .extra_headers = "Retry-After: 0\r\n" }, .err = error.ProviderUnauthorized },
        .{ .reply = .{ .status = 403 }, .err = error.ProviderUnauthorized },
        .{ .reply = .{ .status = 307, .extra_headers = "Location: /retry-test\r\n" }, .err = error.ProviderRequestFailed },
        .{ .reply = .{ .status = 408 }, .err = error.ProviderTimeout },
        .{ .reply = .{ .status = 500 }, .err = error.ProviderUnavailable },
        .{ .reply = .{ .status = 504, .extra_headers = "Retry-After: 0\r\n" }, .err = error.ProviderRetryAfter },
    };
    for (trials) |row| {
        var f: Fixture = undefined;
        const url = try f.start(&.{ row.reply, ok });
        defer t.allocator.free(url);
        defer f.deinit();
        try t.expectError(row.err, request(url, policy(5, 60_000)));
        try t.expectEqual(@as(usize, 1), f.count());
    }

    const partial = Reply{
        .media = "text/event-stream",
        .body = "data: {\"choices\":[{\"delta\":{\"content\":\"visible\"}}]}\n\n" ++
            "data: {\"error\":{\"message\":\"inert fixture marker\"}}\n\n",
    };
    const Trace = struct {
        bytes: usize = 0,
        fn emit(ptr: ?*anyopaque, text: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            self.bytes += text.len;
        }
    };
    var f: Fixture = undefined;
    const url = try f.start(&.{ partial, ok });
    defer t.allocator.free(url);
    defer f.deinit();
    var trace: Trace = .{};
    var body = payload.*;
    try t.expectError(error.ProviderStreamError, transport.postStreamWithOptions(t.allocator, t.io, url, &body, &key_headers, .{
        .protocol = .chat,
        .sink = ai.sse.Sink{ .ptr = &trace, .emitFn = Trace.emit },
    }, policy(5, 60_000)));
    try t.expectEqual(@as(usize, "visible".len), trace.bytes);
    try t.expectEqual(@as(usize, 1), f.count());
}

test "admitted provider retry honors an HTTP date, longer dual hints, and a server veto" {
    const denied = [_]struct { headers: []const u8, err: anyerror }{
        .{ .headers = "Retry-After: 1\r\nRetry-After-Ms: 100\r\n", .err = error.ProviderRetryAfter },
        .{ .headers = "Retry-After: 0\r\nRetry-After-Ms: 1000\r\n", .err = error.ProviderRetryAfter },
        .{ .headers = "Retry-After: 0\r\nRetry-After-Ms: nonsense\r\n", .err = error.ProviderRetryAfter },
        .{ .headers = "Retry-After-Ms: 0\r\nRetry-After-Ms: 0\r\n", .err = error.ProviderRetryAfter },
        .{ .headers = "Retry-After: 0\r\nX-Should-Retry: false\r\n", .err = error.ProviderTransportRetryDeclined },
        .{ .headers = "X-Should-Retry: true\r\nx-should-retry: false\r\n", .err = error.ProviderTransportRetryDeclined },
    };
    for (denied) |row| {
        var f: Fixture = undefined;
        const url = try f.start(&.{ .{ .status = 429, .extra_headers = row.headers }, ok });
        defer t.allocator.free(url);
        defer f.deinit();
        try t.expectError(row.err, request(url, policy(3, 250)));
        try t.expectEqual(@as(usize, 1), f.count());
    }
    {
        var f: Fixture = undefined;
        const url = try f.start(&.{ .{ .status = 429, .extra_headers = "Retry-After-Ms: 0\r\nX-Should-Retry: false\r\n" }, ok });
        defer t.allocator.free(url);
        defer f.deinit();
        try t.expectError(error.ProviderRateLimited, request(url, .{ .http_idle_timeout_ms = 1800 }));
        try t.expectEqual(@as(usize, 1), f.count());
    }
    {
        var f: Fixture = undefined;
        const url = try f.start(&.{
            .{ .status = 429, .extra_headers = "Retry-After: Thu, 01 Jan 1970 00:00:00 GMT\r\n" },
            .{ .status = 503, .extra_headers = "Retry-After-Ms: 0\r\nX-Should-Retry: true\r\n" },
            ok,
        });
        defer t.allocator.free(url);
        defer f.deinit();
        const answer = try request(url, policy(2, 250));
        defer t.allocator.free(answer);
        try t.expectEqualStrings(ok.body, answer);
        try t.expectEqual(@as(usize, 3), f.count());
    }
}
