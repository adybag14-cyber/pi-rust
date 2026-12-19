//! Shared bounded POST transport. Provider secrets belong in request headers,
//! never query strings or URL diagnostics. No credential-bearing redirects.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ai = @import("root.zig");

pub const max_response_bytes = 16 * 1024 * 1024;
pub const default_http_idle_timeout_ms = 300_000;
pub const max_http_idle_timeout_ms = 3_600_000;

pub const max_provider_retry_attempts = 5;
pub const default_provider_retry_delay_ms = 60_000;
pub const max_provider_retry_wait_ms = 300_000;

pub const ProviderRetryPolicy = struct {
    max_retries: usize = 0,
    max_retry_delay_ms: usize = default_provider_retry_delay_ms,

    pub fn valid(self: ProviderRetryPolicy) bool {
        return self.max_retries <= max_provider_retry_attempts and self.max_retry_delay_ms <= max_http_idle_timeout_ms;
    }

    fn acceptsServerDelay(self: ProviderRetryPolicy, delay: usize) bool {
        return self.max_retry_delay_ms == 0 or delay <= self.max_retry_delay_ms;
    }
};

pub const RequestOptions = struct {
    http_idle_timeout_ms: ?usize = null,
    provider_retry: ProviderRetryPolicy = .{},
    replay_admission: enum { deny, no_tool_effects } = .deny,
};

// Only the model limits this client can enforce. Check the exact encoded
// body (including schemas and attachment encoding) before opening a socket.
pub const InputLimits = struct {
    pub const Images = struct { maxPerRequest: usize };
    maxRequestBytes: ?usize = null,
    images: ?Images = null,

    pub fn validate(self: InputLimits) !void {
        if (self.maxRequestBytes) |limit| if (limit == 0 or limit > 1_000_000_000) return error.InvalidRequestLimit;
        if (self.images) |images| if (images.maxPerRequest > 1_000_000) return error.InvalidImageLimit;
    }

    pub fn cap(self: InputLimits, explicit: ?usize) InputLimits {
        var result = self;
        if (explicit) |n| result.maxRequestBytes = @min(n, self.maxRequestBytes orelse n);
        return result;
    }

    pub fn check(self: InputLimits, body_bytes: usize, messages: []const ai.ChatMessage) !void {
        try self.validate();
        if (self.maxRequestBytes) |limit| if (body_bytes > limit) return error.PromptTooLarge;
        if (self.images) |images| {
            var remaining = images.maxPerRequest;
            for (messages) |msg| {
                if (msg.images.len > remaining) return error.ImageLimitExceeded;
                remaining -= msg.images.len;
            }
        }
    }
};

test "request limits account for every message and never relax declared maxima" {
    const limits: InputLimits = .{ .maxRequestBytes = 500, .images = .{ .maxPerRequest = 1 } };
    const msg: ai.ChatMessage = .{ .role = "user", .content = "content", .images = &.{.{ .format = .png, .data = "test" }} };
    try limits.cap(800).check(500, &.{msg});
    try std.testing.expectError(error.PromptTooLarge, limits.cap(800).check(501, &.{}));
    try std.testing.expectError(error.PromptTooLarge, limits.cap(20).check(21, &.{}));
    try std.testing.expectError(error.ImageLimitExceeded, limits.check(50, &.{ msg, msg }));
}

pub fn endpoint(gpa: Allocator, base: []const u8, suffix: []const u8) ![]u8 {
    const uri = try std.Uri.parse(base);
    if (uri.host == null or uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return error.InvalidBaseUrl;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https") and !std.ascii.eqlIgnoreCase(uri.scheme, "http")) return error.InvalidBaseUrl;
    return std.fmt.allocPrint(gpa, "{s}/{s}", .{ std.mem.trimEnd(u8, base, "/"), std.mem.trimStart(u8, suffix, "/") });
}

pub fn post(gpa: Allocator, io: Io, url: []const u8, payload: []u8, sensitive: []const std.http.Header) ![]u8 {
    return postWithIdleTimeout(gpa, io, url, payload, sensitive, null);
}
pub fn postStream(gpa: Allocator, io: Io, url: []const u8, payload: []u8, sensitive: []const std.http.Header, config: ai.sse.Config) !ai.ModelResponse {
    return postStreamWithIdleTimeout(gpa, io, url, payload, sensitive, config, null);
}

/// With an idle timeout, each pending HTTP read has its own inactivity limit.
/// Null preserves the transport behavior for existing Zig SDK consumers.
pub fn postWithIdleTimeout(gpa: Allocator, io: Io, url: []const u8, payload: []u8, sensitive: []const std.http.Header, idle_ms: ?usize) ![]u8 {
    return postWithOptions(gpa, io, url, payload, sensitive, .{ .http_idle_timeout_ms = idle_ms });
}
pub fn postStreamWithIdleTimeout(gpa: Allocator, io: Io, url: []const u8, payload: []u8, sensitive: []const std.http.Header, config: ai.sse.Config, idle_ms: ?usize) !ai.ModelResponse {
    return postStreamWithOptions(gpa, io, url, payload, sensitive, config, .{ .http_idle_timeout_ms = idle_ms });
}

pub fn postWithOptions(gpa: Allocator, io: Io, url: []const u8, payload: []u8, sensitive: []const std.http.Header, options: RequestOptions) ![]u8 {
    return request(gpa, io, url, payload, sensitive, false, null, options);
}
pub fn postStreamWithOptions(gpa: Allocator, io: Io, url: []const u8, payload: []u8, sensitive: []const std.http.Header, config: ai.sse.Config, options: RequestOptions) !ai.ModelResponse {
    return request(gpa, io, url, payload, sensitive, true, config, options);
}

// Below the HTTP parser and above the plain/TLS connection reader. A refill
// waits for at least one newly available HTTP byte, not a complete header,
// JSON document or SSE event. Parsing, decompression and sink work are not
// counted as inactivity. The pending read always joins before buffers or the
// connection can be freed. No timers, new buffers or workers when disabled.
const IdleReader = struct {
    interface: Io.Reader,
    source: *Io.Reader,
    io: Io,
    duration: Io.Clock.Duration,
    reading_body: bool = false,
    failure: ?anyerror = null,

    fn init(io: Io, source: *Io.Reader, buffer: []u8, ms: usize) IdleReader {
        return .{
            .interface = .{ .vtable = &.{ .stream = stream, .readVec = readVec }, .buffer = buffer, .seek = 0, .end = 0 },
            .source = source,
            .io = io,
            .duration = .{ .clock = .awake, .raw = .fromMilliseconds(@intCast(ms)) },
        };
    }

    fn fill(source: *Io.Reader, io: Io, ready: *Io.Event) Io.Reader.Error!void {
        defer ready.set(io);
        _ = try source.peekGreedy(1);
    }

    fn fail(self: *IdleReader, err: anyerror) Io.Reader.Error {
        self.failure = err;
        return error.ReadFailed;
    }

    fn available(self: *IdleReader) Io.Reader.Error![]const u8 {
        if (self.failure != null) return error.ReadFailed;
        if (self.source.bufferedLen() != 0) return self.source.buffered();
        var ready: Io.Event = .unset;
        const deadline = (Io.Timeout{ .duration = self.duration }).toDeadline(self.io);
        var pending = self.io.concurrent(fill, .{ self.source, self.io, &ready }) catch |err| return self.fail(err);
        var joined = false;
        defer if (!joined) {
            pending.cancel(self.io) catch {};
        };
        ready.waitTimeout(self.io, deadline) catch |err| switch (err) {
            error.Timeout => if (!ready.isSet()) return self.fail(if (self.reading_body) error.ProviderHttpBodyIdleTimeout else error.ProviderHttpHeaderIdleTimeout),
            error.Canceled => return self.fail(error.Canceled),
        };
        joined = true;
        try pending.await(self.io);
        return self.source.buffered();
    }

    fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        if (limit == .nothing) return 0;
        const self: *IdleReader = @alignCast(@fieldParentPtr("interface", r));
        const data = try self.available();
        const n = try w.write(data[0..@min(@intFromEnum(limit), data.len)]);
        self.source.toss(n);
        return n;
    }

    fn readVec(r: *Io.Reader, vec: [][]u8) Io.Reader.Error!usize {
        const self: *IdleReader = @alignCast(@fieldParentPtr("interface", r));
        const data = try self.available();
        const destination = if (vec[0].len == 0) r.buffer[r.end..] else vec[0];
        const n = @min(destination.len, data.len);
        @memcpy(destination[0..n], data[0..n]);
        self.source.toss(n);
        if (vec[0].len != 0) return n;
        r.end += n;
        return 0;
    }

    fn translate(reader: ?*const IdleReader, err: anyerror) anyerror {
        if (reader) |idle| return idle.failure orelse err;
        return err;
    }
};

const RetryHint = union(enum) {
    none,
    transient_status,
    server_delay_ms: usize,
};

fn retryDigits(text: []const u8) ?usize {
    if (text.len == 0) return null;
    for (text) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(usize, text, 10) catch null;
}

fn daysBeforeYear(year: i64) i64 {
    const prev = year - 1;
    return 365 * prev + @divFloor(prev, 4) - @divFloor(prev, 100) + @divFloor(prev, 400);
}

fn parseImfFixdateMs(date: []const u8) ?i64 {
    if (date.len != 29 or !std.mem.eql(u8, date[3..5], ", ") or date[7] != ' ' or
        date[11] != ' ' or date[16] != ' ' or date[19] != ':' or date[22] != ':' or
        !std.mem.eql(u8, date[25..29], " GMT")) return null;
    const weekdays = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    const weekday = for (weekdays, 0..) |name, idx| {
        if (std.mem.eql(u8, date[0..3], name)) break idx;
    } else return null;
    const month = for (months, 0..) |name, idx| {
        if (std.mem.eql(u8, date[8..11], name)) break idx;
    } else return null;
    const day = retryDigits(date[5..7]) orelse return null;
    const year = retryDigits(date[12..16]) orelse return null;
    const hour = retryDigits(date[17..19]) orelse return null;
    const minute = retryDigits(date[20..22]) orelse return null;
    const second = retryDigits(date[23..25]) orelse return null;
    if (year < 1970 or day == 0 or hour > 23 or minute > 59 or second > 59) return null;
    const leap = year % 4 == 0 and (year % 100 != 0 or year % 400 == 0);
    const month_days = [_]usize{ 31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    if (day > month_days[month]) return null;
    var days = daysBeforeYear(@intCast(year)) - daysBeforeYear(1970) + @as(i64, @intCast(day - 1));
    for (month_days[0..month]) |length| days += @intCast(length);
    if (@mod(days + 4, 7) != @as(i64, @intCast(weekday))) return null;
    return (days * 86_400 + @as(i64, @intCast(hour * 3600 + minute * 60 + second))) * 1000;
}

fn standardRetryAfterMs(raw: []const u8, now_ms: i64) ?usize {
    const text = std.mem.trim(u8, raw, " \t");
    if (retryDigits(text)) |seconds| return std.math.mul(usize, seconds, 1000) catch null;
    const until = parseImfFixdateMs(text) orelse return null;
    if (until <= now_ms) return 0;
    return std.math.cast(usize, @as(i128, until) - @as(i128, now_ms));
}

fn providerBackoffMs(retried: usize) usize {
    std.debug.assert(retried < max_provider_retry_attempts);
    return @min(@as(usize, 2000), @as(usize, 250) << @intCast(retried));
}

fn request(gpa: Allocator, io: Io, url: []const u8, payload: []u8, sensitive: []const std.http.Header, comptime streaming: bool, config: ?ai.sse.Config, options: RequestOptions) !(if (streaming) ai.ModelResponse else []u8) {
    const idle_ms = options.http_idle_timeout_ms;
    if (idle_ms) |ms| if (ms == 0 or ms > max_http_idle_timeout_ms) return error.InvalidHttpIdleTimeout;
    const policy = options.provider_retry;
    if (!policy.valid()) return error.InvalidProviderRetryPolicy;
    for (sensitive) |h| {
        if (h.value.len == 0 or std.mem.indexOfAny(u8, h.value, "\r\n\x00") != null) return error.InvalidHeader;
    }
    const allowed = if (options.replay_admission == .no_tool_effects) policy.max_retries else 0;
    var retried: usize = 0;
    var wait_budget: usize = max_provider_retry_wait_ms;
    while (true) {
        try io.checkCancel();
        var hint: RetryHint = .none;
        return requestOnce(gpa, io, url, payload, sensitive, streaming, config, idle_ms, allowed != 0, &hint) catch |err| {
            if (retried < allowed) {
                const delay: ?usize = switch (hint) {
                    .none => null,
                    .transient_status => providerBackoffMs(retried),
                    .server_delay_ms => |ms| if (policy.acceptsServerDelay(ms)) ms else null,
                };
                if (delay) |ms| if (ms <= wait_budget) {
                    retried += 1;
                    wait_budget -= ms;
                    if (ms != 0) try io.sleep(.fromMilliseconds(@intCast(ms)), .awake);
                    continue;
                };
            }
            if (retried != 0 and (err == error.ProviderRateLimited or err == error.ProviderUnavailable))
                return error.ProviderTransportRetryExhausted;
            return err;
        };
    }
}

fn requestOnce(gpa: Allocator, io: Io, url: []const u8, payload: []u8, sensitive: []const std.http.Header, comptime streaming: bool, config: ?ai.sse.Config, idle_ms: ?usize, retry_admitted: bool, retry: *RetryHint) !(if (streaming) ai.ModelResponse else []u8) {
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var idle_buffer: ?[]u8 = null;
    defer if (idle_buffer) |buffer| gpa.free(buffer);
    var idle_storage: IdleReader = undefined;
    var req = try client.request(.POST, try std.Uri.parse(url), .{
        .keep_alive = false,
        .redirect_behavior = .unhandled,
        .headers = .{ .content_type = .{ .override = "application/json" } },
        // Zig 0.16 sendHead serializes extra_headers but not privileged_headers.
        // Keep redirects explicitly disabled above; never resend this request.
        .extra_headers = sensitive,
    });
    defer req.deinit();
    try req.sendBodyComplete(payload);
    const idle: ?*IdleReader = if (idle_ms) |ms| blk: {
        const underlying = req.reader.in;
        idle_buffer = try gpa.alloc(u8, underlying.buffer.len);
        idle_storage = IdleReader.init(io, underlying, idle_buffer.?, ms);
        req.reader.in = &idle_storage.interface;
        break :blk &idle_storage;
    } else null;
    var response = req.receiveHead(&.{}) catch |err| return IdleReader.translate(idle, err);
    if (idle) |timer| timer.reading_body = true;
    const code = @intFromEnum(response.head.status);
    const transient = code == 429 or code == 503;
    if (code == 429 or code >= 500) {
        var headers = response.head.iterateHeaders();
        var after: ?[]const u8 = null;
        var extended: ?[]const u8 = null;
        var veto = false;
        while (headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "Retry-After")) {
                if (after != null) return error.ProviderRetryAfter;
                after = header.value;
            } else if (transient and retry_admitted) {
                if (std.ascii.eqlIgnoreCase(header.name, "retry-after-ms")) {
                    if (extended != null) return error.ProviderRetryAfter;
                    extended = header.value;
                } else if (std.ascii.eqlIgnoreCase(header.name, "x-should-retry") and
                    !std.ascii.eqlIgnoreCase(std.mem.trim(u8, header.value, " \t"), "true"))
                {
                    veto = true;
                }
            }
        }
        if (veto) return error.ProviderTransportRetryDeclined;
        if (after != null or extended != null) {
            if (transient and retry_admitted) {
                const standard: usize = if (after) |value|
                    standardRetryAfterMs(value, @intCast(Io.Timestamp.now(io, .real).toMilliseconds())) orelse return error.ProviderRetryAfter
                else
                    0;
                const milliseconds: usize = if (extended) |value|
                    retryDigits(std.mem.trim(u8, value, " \t")) orelse return error.ProviderRetryAfter
                else
                    0;
                retry.* = .{ .server_delay_ms = @max(standard, milliseconds) };
            }
            return error.ProviderRetryAfter;
        }
    }
    if (transient and retry_admitted) retry.* = .transient_status;
    switch (code) {
        200...299 => {},
        401, 403 => return error.ProviderUnauthorized,
        404 => return error.ProviderNotFound,
        408, 504 => return error.ProviderTimeout,
        413 => return error.PromptTooLarge,
        429 => return error.ProviderRateLimited,
        500...503, 505...599 => return error.ProviderUnavailable,
        else => return error.ProviderRequestFailed,
    }
    if (response.head.content_length) |n| if (n > max_response_bytes) return error.ResponseTooLarge;
    const buffer_len: usize = switch (response.head.content_encoding) {
        .identity => 0,
        .zstd => std.compress.zstd.default_window_len,
        .gzip, .deflate => std.compress.flate.max_window_len,
        .compress => return error.UnsupportedCompressionMethod,
    };
    const buffer = try gpa.alloc(u8, buffer_len);
    defer gpa.free(buffer);
    var transfer_buffer: [256]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buffer, &decompress, buffer);
    if (streaming) return ai.sse.read(gpa, reader, config.?) catch |err| return IdleReader.translate(idle, err);
    return reader.allocRemaining(gpa, .limited(max_response_bytes)) catch |err| switch (err) {
        error.StreamTooLong => error.ResponseTooLarge,
        else => IdleReader.translate(idle, err),
    };
}

test "join provider endpoints without query-string credentials or double separators" {
    const gpa = std.testing.allocator;
    const url = try endpoint(gpa, "http://127.0.0.1:8123/v1/", "/responses");
    defer gpa.free(url);
    try std.testing.expectEqualStrings("http://127.0.0.1:8123/v1/responses", url);
    try std.testing.expectError(error.InvalidBaseUrl, endpoint(gpa, "https://local.example?query=value", "path"));
}

test {
    _ = @import("transport_retry_fixture.zig");
}

test "HTTP Retry-After dates have exact UTC, leap-day and arithmetic bounds" {
    const t = std.testing;
    try t.expectEqual(@as(?i64, 0), parseImfFixdateMs("Thu, 01 Jan 1970 00:00:00 GMT"));
    try t.expectEqual(@as(?i64, 951827696000), parseImfFixdateMs("Tue, 29 Feb 2000 12:34:56 GMT"));
    try t.expectEqual(@as(?usize, 9000), standardRetryAfterMs("Thu, 01 Jan 1970 00:00:10 GMT", 1000));
    try t.expectEqual(@as(?usize, 0), standardRetryAfterMs("Thu, 01 Jan 1970 00:00:10 GMT", 10001));
    try t.expectEqual(@as(?usize, 17000), standardRetryAfterMs(" 17 ", 1001));
    for ([_][]const u8{
        "Wed, 01 Jan 1970 00:00:00 GMT",
        "Fri, 29 Feb 2001 12:34:56 GMT",
        "Thu, 01 Jan 1970 00:00:00 UTC",
        "Thu, 01 Jan 1970 00:00:60 GMT",
        "Thursday, 01-Jan-70 00:00:00 GMT",
        "Thu Jan  1 00:00:00 1970",
        "99999999999999999999999999999999",
        "-1",
    }) |raw| try t.expect(standardRetryAfterMs(raw, 0) == null);
}
