//! Shared bounded POST transport. Provider secrets belong in request headers,
//! never query strings or URL diagnostics. No credential-bearing redirects.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ai = @import("root.zig");

pub const max_response_bytes = 16 * 1024 * 1024;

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
    return request(gpa, io, url, payload, sensitive, false, null);
}
pub fn postStream(gpa: Allocator, io: Io, url: []const u8, payload: []u8, sensitive: []const std.http.Header, config: ai.sse.Config) !ai.ModelResponse {
    return request(gpa, io, url, payload, sensitive, true, config);
}
fn request(gpa: Allocator, io: Io, url: []const u8, payload: []u8, sensitive: []const std.http.Header, comptime streaming: bool, config: ?ai.sse.Config) !(if (streaming) ai.ModelResponse else []u8) {
    for (sensitive) |h| {
        if (h.value.len == 0 or std.mem.indexOfAny(u8, h.value, "\r\n\x00") != null) return error.InvalidHeader;
    }
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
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
    var response = try req.receiveHead(&.{});
    const code = @intFromEnum(response.head.status);
    // If the service declares its own cooldown, do not substitute our local
    // backoff or resend early. Leave scheduling of that case to the caller.
    if (code == 429 or code >= 500) {
        var headers = response.head.iterateHeaders();
        while (headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "Retry-After")) return error.ProviderRetryAfter;
        }
    }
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
    if (streaming) return ai.sse.read(gpa, reader, config.?);
    return reader.allocRemaining(gpa, .limited(max_response_bytes)) catch |err| switch (err) {
        error.StreamTooLong => error.ResponseTooLarge,
        else => err,
    };
}

test "join provider endpoints without query-string credentials or double separators" {
    const gpa = std.testing.allocator;
    const url = try endpoint(gpa, "http://127.0.0.1:8123/v1/", "/responses");
    defer gpa.free(url);
    try std.testing.expectEqualStrings("http://127.0.0.1:8123/v1/responses", url);
    try std.testing.expectError(error.InvalidBaseUrl, endpoint(gpa, "https://local.example?query=value", "path"));
}
