//! Bounded local PNG downscaling for explicit image preparation.
//! First slice: one non-interlaced 8-bit RGB/RGBA raster; no external codecs,
//! palette, animation, colour transforms, metadata projection or file I/O.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;

pub const byte_limit = 2 * 1024 * 1024;
const pixel_limit = 8 * 1024 * 1024;
const maximum_input_edge = 8192;
const maximum_output_edge = 2000;
const signature = "\x89PNG\r\n\x1a\n";
const framing_bytes = signature.len + (13 + 12) + 12 + 12;

const Shape = struct {
    w: usize,
    h: usize,
    components: usize,

    fn stride(self: Shape) usize {
        return 1 + self.w * self.components;
    }

    fn rasterBytes(self: Shape) usize {
        return self.stride() * self.h;
    }
};

pub const Result = struct {
    bytes: []u8,
    width: usize,
    height: usize,
};

const Chunk = struct {
    kind: *const [4]u8,
    body: []const u8,
};

fn checksum(kind: *const [4]u8, data: []const u8) u32 {
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    return crc.final();
}

fn chunk(bytes: []const u8, at: *usize) !Chunk {
    const tail = bytes[at.*..];
    if (tail.len < 12) return error.InvalidPng;
    const size = std.mem.readInt(u32, tail[0..4], .big);
    if (size > tail.len - 12) return error.InvalidPng;
    const kind = tail[4..8];
    const data = tail[8..][0..size];
    if (checksum(kind, data) != std.mem.readInt(u32, tail[8 + size ..][0..4], .big))
        return error.InvalidPng;
    at.* += 12 + size;
    return .{ .kind = kind, .body = data };
}

fn eq(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, left, right);
}

fn header(bytes: []const u8, at: *usize) !Shape {
    if (bytes.len > byte_limit) return error.PngLimitExceeded;
    if (!std.mem.startsWith(u8, bytes, signature)) return error.InvalidPng;
    const head = try chunk(bytes, at);
    if (!eq(head.kind, "IHDR") or head.body.len != 13) return error.InvalidPng;
    const w = std.mem.readInt(u32, head.body[0..4], .big);
    const h = std.mem.readInt(u32, head.body[4..8], .big);
    if (w == 0 or h == 0 or w > maximum_input_edge or h > maximum_input_edge or
        @as(u64, w) * h > pixel_limit) return error.PngLimitExceeded;
    if (head.body[8] != 8 or head.body[10] != 0 or head.body[11] != 0 or head.body[12] != 0)
        return error.UnsupportedPng;
    return .{ .w = w, .h = h, .components = switch (head.body[9]) {
        2 => 3,
        6 => 4,
        else => return error.UnsupportedPng,
    } };
}

fn paeth(a: u8, b: u8, c: u8) u8 {
    const guess = @as(i16, a) + b - c;
    const da = @abs(guess - a);
    const db = @abs(guess - b);
    const dc = @abs(guess - c);
    if (da <= db and da <= dc) return a;
    return if (db <= dc) b else c;
}

fn predictor(filter: u8, left: u8, up: u8, corner: u8) !u8 {
    return switch (filter) {
        0 => 0,
        1 => left,
        2 => up,
        3 => @intCast((@as(u16, left) + up) / 2),
        4 => paeth(left, up, corner),
        else => error.InvalidPng,
    };
}

fn unfilter(scan: []u8, shape: Shape) !void {
    const stride = shape.stride();
    if (scan.len != shape.rasterBytes()) return error.InvalidPng;
    for (0..shape.h) |y| {
        const base = y * stride;
        const row = scan[base + 1 ..][0 .. stride - 1];
        const above = if (y > 0) scan[base - stride + 1 ..][0 .. stride - 1] else null;
        const filter = scan[base];
        if (filter > 4) return error.InvalidPng;
        for (row, 0..) |*dst, x| {
            const has_left = x >= shape.components;
            const left = if (has_left) row[x - shape.components] else 0;
            const up = if (above) |last| last[x] else 0;
            const corner = if (above) |last| (if (has_left) last[x - shape.components] else 0) else 0;
            dst.* +%= try predictor(filter, left, up, corner);
        }
    }
}

fn decode(a: Allocator, bytes: []const u8) !struct { shape: Shape, raster: []u8 } {
    var pos: usize = signature.len;
    const shape = try header(bytes, &pos);
    var packed_bytes: std.ArrayList(u8) = .empty;
    defer packed_bytes.deinit(a);
    var count: usize = 0;
    while (true) {
        const item = try chunk(bytes, &pos);
        count += 1;
        if (count > 64) return error.PngLimitExceeded;
        if (eq(item.kind, "IEND")) {
            if (item.body.len != 0 or pos != bytes.len or packed_bytes.items.len == 0) return error.InvalidPng;
            break;
        }
        if (!eq(item.kind, "IDAT")) return error.UnsupportedPng;
        try packed_bytes.appendSlice(a, item.body);
    }
    const window = try a.alloc(u8, flate.max_window_len);
    defer a.free(window);
    var input: Io.Reader = .fixed(packed_bytes.items);
    var inflate: flate.Decompress = .init(&input, .zlib, window);
    const raster = try inflate.reader.allocRemaining(a, .limited(shape.rasterBytes() + 1));
    errdefer a.free(raster);
    if (input.bufferedLen() != 0 or raster.len != shape.rasterBytes()) return error.InvalidPng;
    try unfilter(raster, shape);
    return .{ .shape = shape, .raster = raster };
}

fn writeChunk(writer: *Io.Writer, kind: *const [4]u8, data: []const u8) !void {
    var number: [4]u8 = undefined;
    std.mem.writeInt(u32, &number, @intCast(data.len), .big);
    try writer.writeAll(&number);
    try writer.writeAll(kind);
    try writer.writeAll(data);
    std.mem.writeInt(u32, &number, checksum(kind, data), .big);
    try writer.writeAll(&number);
}

fn encode(a: Allocator, shape: Shape, raster: []const u8) ![]u8 {
    const packed_storage = try a.alloc(u8, byte_limit - framing_bytes);
    defer a.free(packed_storage);
    const window = try a.alloc(u8, flate.max_window_len);
    defer a.free(window);
    var packed_writer: Io.Writer = .fixed(packed_storage);
    var encoder = try flate.Compress.init(&packed_writer, window, .zlib, .fastest);
    try encoder.writer.writeAll(raster);
    try encoder.finish();
    const packed_bytes = packed_writer.buffered();

    var head: [13]u8 = @splat(0);
    std.mem.writeInt(u32, head[0..4], @intCast(shape.w), .big);
    std.mem.writeInt(u32, head[4..8], @intCast(shape.h), .big);
    head[8] = 8;
    head[9] = if (shape.components == 3) 2 else 6;
    const out = try a.alloc(u8, framing_bytes + packed_bytes.len);
    errdefer a.free(out);
    var writer: Io.Writer = .fixed(out);
    try writer.writeAll(signature);
    try writeChunk(&writer, "IHDR", &head);
    try writeChunk(&writer, "IDAT", packed_bytes);
    try writeChunk(&writer, "IEND", "");
    std.debug.assert(writer.buffered().len == out.len);
    return out;
}

/// Return null for an already-admitted small raster. This API is never
/// called automatically by the transport or by a configured project.
pub fn downscale(a: Allocator, bytes: []const u8, edge: usize) !?Result {
    if (edge == 0 or edge > maximum_output_edge) return error.PngLimitExceeded;
    const decoded = try decode(a, bytes);
    defer a.free(decoded.raster);
    const old = decoded.shape;
    const longest = @max(old.w, old.h);
    if (longest <= edge) return null;
    const shape: Shape = .{
        .w = @max(1, old.w * edge / longest),
        .h = @max(1, old.h * edge / longest),
        .components = old.components,
    };
    const resized = try a.alloc(u8, shape.rasterBytes());
    defer a.free(resized);
    for (0..shape.h) |y| {
        const from_row = (y * old.h / shape.h) * old.stride() + 1;
        const to_row = y * shape.stride() + 1;
        resized[to_row - 1] = 0;
        for (0..shape.w) |x| {
            const from = from_row + (x * old.w / shape.w) * old.components;
            const to = to_row + x * shape.components;
            @memcpy(resized[to..][0..shape.components], decoded.raster[from..][0..shape.components]);
        }
    }
    return .{ .bytes = try encode(a, shape, resized), .width = shape.w, .height = shape.h };
}

test "all five PNG row filters recover deterministic RGB bytes" {
    const t = std.testing;
    const shape: Shape = .{ .w = 2, .h = 2, .components = 3 };
    const want = [_][6]u8{ .{ 10, 20, 30, 40, 50, 60 }, .{ 7, 66, 111, 1, 100, 250 } };
    for (0..5) |f| {
        const filter: u8 = @intCast(f);
        var rows: [14]u8 = undefined;
        for (want, 0..) |row, y| {
            rows[y * 7] = filter;
            for (row, 0..) |value, x| {
                const prev = if (x >= 3) row[x - 3] else 0;
                const above = if (y > 0) want[y - 1][x] else 0;
                const corner = if (y > 0 and x >= 3) want[y - 1][x - 3] else 0;
                rows[y * 7 + x + 1] = value -% try predictor(filter, prev, above, corner);
            }
        }
        try unfilter(&rows, shape);
        try t.expectEqualSlices(u8, &want[0], rows[1..7]);
        try t.expectEqualSlices(u8, &want[1], rows[8..14]);
    }
}

test "owned RGBA raster reduces proportionally; alpha and exact sampled pixels survive" {
    const t = std.testing;
    const a = t.allocator;
    const shape: Shape = .{ .w = 4, .h = 2, .components = 4 };
    const rows = [_]u8{
        0, 9, 10, 11, 12, 40, 41, 42, 43, 50, 51, 52, 53, 70, 71, 72, 73,
        0, 2,  3,  4,  5, 90, 91, 92, 93, 99, 98, 97, 96,  6,  6,  8,  9,
    };
    const input = try encode(a, shape, &rows);
    defer a.free(input);
    try t.expect((try downscale(a, input, 4)) == null);
    const small = (try downscale(a, input, 2)) orelse return error.ExpectedNativeResize;
    defer a.free(small.bytes);
    try t.expectEqual(@as(usize, 2), small.width);
    try t.expectEqual(@as(usize, 1), small.height);
    const reopened = try decode(a, small.bytes);
    defer a.free(reopened.raster);
    try t.expectEqualSlices(u8, &.{ 0, 9, 10, 11, 12, 50, 51, 52, 53 }, reopened.raster);
    input[20] ^= 1;
    try t.expectError(error.InvalidPng, downscale(a, input, 2));
    try t.expectError(error.PngLimitExceeded, downscale(a, input, 0));
}
