//! Explicit user image attachments. Validate encoding and signatures, not
//! pixel contents unless the local CLI explicitly opts into bounded PNG
//! preparation. Never resolve URLs or write image bytes out.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const base64 = std.base64.standard;

pub const max_file_bytes = 2 * 1024 * 1024;
pub const max_prompt_bytes = 4 * 1024 * 1024;
pub const max_count = 4;
pub const max_session_bytes = 16 * 1024 * 1024;

pub const Format = enum {
    png,
    jpeg,
    gif,
    webp,

    pub fn mime(self: Format) []const u8 {
        return switch (self) {
            .png => "image/png",
            .jpeg => "image/jpeg",
            .gif => "image/gif",
            .webp => "image/webp",
        };
    }
};

pub const Image = struct {
    format: Format,
    data: []const u8,

    pub fn url(self: Image, arena: Allocator) ![]const u8 {
        return std.fmt.allocPrint(arena, "data:{s};base64,{s}", .{ self.format.mime(), self.data });
    }
};

pub fn identify(bytes: []const u8) ?Format {
    if (bytes.len >= 24 and std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR")) return .png;
    if (bytes.len >= 4 and std.mem.startsWith(u8, bytes, "\xff\xd8\xff")) return .jpeg;
    if (bytes.len >= 10 and (std.mem.startsWith(u8, bytes, "GIF87a") or std.mem.startsWith(u8, bytes, "GIF89a"))) return .gif;
    if (bytes.len >= 16 and std.mem.startsWith(u8, bytes, "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) return .webp;
    return null;
}

/// Explicit -- or @ attachments only. Project resources cannot cause image
/// bytes to be attached; the read tool still accepts UTF-8 text only.
pub const Builder = struct {
    items: std.ArrayList(Image) = .empty,
    bytes: usize = 0,
    // Only the explicitly opted-in local CLI path supplies this scratch
    // allocator. SDK, RPC and regular attachment behaviour stay unchanged.
    local_png_resize_allocator: ?Allocator = null,

    fn check(self: Builder, n: usize) !void {
        if (self.items.items.len >= max_count or n > max_file_bytes or n > max_prompt_bytes - self.bytes) return error.ImageLimitExceeded;
    }

    pub fn add(self: *Builder, arena: Allocator, bytes: []const u8) !void {
        try self.check(bytes.len);
        const format = identify(bytes) orelse return error.UnsupportedImage;
        const resize = self.local_png_resize_allocator;
        const edge = 2000;
        const large_png = format == .png and
            (std.mem.readInt(u32, bytes[16..20], .big) > edge or std.mem.readInt(u32, bytes[20..24], .big) > edge);
        const scaled = if (large_png and resize != null)
            try @import("png_resize.zig").downscale(resize.?, bytes, edge)
        else
            null;
        defer if (scaled) |result| resize.?.free(result.bytes);
        const payload = if (scaled) |result| result.bytes else bytes;
        const budget = @max(bytes.len, payload.len);
        try self.check(budget);
        const data = try arena.alloc(u8, base64.Encoder.calcSize(payload.len));
        try self.items.append(arena, .{ .format = format, .data = base64.Encoder.encode(data, payload) });
        self.bytes += budget;
    }

    fn addEncoded(self: *Builder, arena: Allocator, mime_type: []const u8, data: []const u8) !void {
        const n = base64.Decoder.calcSizeForSlice(data) catch return error.InvalidImageData;
        try self.check(n);
        const bytes = try arena.alloc(u8, n);
        defer arena.free(bytes);
        base64.Decoder.decode(bytes, data) catch return error.InvalidImageData;
        const format = identify(bytes) orelse return error.UnsupportedImage;
        if (!std.mem.eql(u8, format.mime(), mime_type)) return error.ImageTypeMismatch;
        try self.items.append(arena, .{ .format = format, .data = data });
        self.bytes += n;
    }
};

fn field(obj: Value, key: []const u8) ![]const u8 {
    if (obj != .object) return error.InvalidImage;
    const val = obj.object.get(key) orelse return error.InvalidImage;
    if (val != .string) return error.InvalidImage;
    return val.string;
}

pub fn fromRpc(arena: Allocator, value: Value, blocked: bool) ![]const Image {
    if (value != .array) return error.InvalidImage;
    if (value.array.items.len > 0 and blocked) return error.ImagesBlocked;
    var builder = Builder{};
    for (value.array.items) |entry| {
        if (!std.mem.eql(u8, try field(entry, "type"), "image")) return error.InvalidImage;
        try builder.addEncoded(arena, try field(entry, "mimeType"), try field(entry, "data"));
    }
    return builder.items.items;
}

pub fn encodedSize(images: []const Image) usize {
    var total: usize = 0;
    for (images) |img| total +|= img.data.len;
    return total;
}

pub fn clone(gpa: Allocator, src: []const Image) ![]const Image {
    if (src.len == 0) return &.{};
    const copy = try gpa.alloc(Image, src.len);
    var count: usize = 0;
    errdefer {
        for (copy[0..count]) |img| gpa.free(img.data);
        gpa.free(copy);
    }
    for (src, 0..) |img, i| {
        copy[i] = .{ .format = img.format, .data = try gpa.dupe(u8, img.data) };
        count += 1;
    }
    return copy;
}

pub fn free(gpa: Allocator, images: []const Image) void {
    if (images.len == 0) return;
    for (images) |img| gpa.free(img.data);
    gpa.free(images);
}

test "image signatures and prompt caps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var builder = Builder{};
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01";
    try builder.add(arena.allocator(), png);
    try std.testing.expectError(error.ImageTypeMismatch, builder.addEncoded(arena.allocator(), "image/jpeg", builder.items.items[0].data));
    try std.testing.expectError(error.UnsupportedImage, builder.add(arena.allocator(), "not a PNG"));
    for (1..max_count) |_| try builder.add(arena.allocator(), png);
    try std.testing.expectError(error.ImageLimitExceeded, builder.add(arena.allocator(), png));
    const copied = try clone(std.testing.allocator, builder.items.items);
    defer free(std.testing.allocator, copied);
    try std.testing.expectEqualStrings(builder.items.items[0].data, copied[0].data);
    try std.testing.expect(copied[0].data.ptr != builder.items.items[0].data.ptr);
}
