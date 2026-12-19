//! Bounded borrowed input for the WebSocket text client subset.
//! RFC 6455 sections 5.2, 5.4 and 5.5; no extensions or binary messages.
//! The decoder does not open a socket, produce wire output or dispatch events.
const std = @import("std");

pub const max_payload_bytes = 1024 * 1024;
pub const max_header_bytes = 10;

pub const Opcode = enum(u4) {
    continuation = 0,
    text = 1,
    close = 8,
    ping = 9,
    pong = 10,
};

pub const Frame = struct {
    opcode: Opcode,
    final: bool,
    payload: []const u8,
    consumed: usize,
};

pub const DecodeError = error{
    InvalidWebSocketFrameLimit,
    UnsupportedWebSocketExtension,
    MaskedWebSocketServerFrame,
    UnsupportedWebSocketOpcode,
    NonCanonicalWebSocketLength,
    InvalidWebSocketControlFrame,
    WebSocketFrameTooLarge,
};

/// The caller owns source and any buffering. A null result means that this
/// exact prefix can still become one valid frame. Text UTF-8 validation is
/// done on the completed message, not on arbitrary frame boundaries.
pub fn takeServerFrame(source: []const u8, budget: usize) DecodeError!?Frame {
    if (budget > max_payload_bytes) return error.InvalidWebSocketFrameLimit;
    if (source.len == 0) return null;
    const first = source[0];
    if ((first & 0x70) != 0) return error.UnsupportedWebSocketExtension;
    const final = (first & 0x80) != 0;
    const opcode: Opcode = switch (first & 0x0f) {
        0 => .continuation,
        1 => .text,
        8 => .close,
        9 => .ping,
        10 => .pong,
        else => return error.UnsupportedWebSocketOpcode,
    };
    const control = @intFromEnum(opcode) >= 8;
    if (control and !final) return error.InvalidWebSocketControlFrame;
    if (source.len == 1) return null;
    const second = source[1];
    if ((second & 0x80) != 0) return error.MaskedWebSocketServerFrame;
    const short = second & 0x7f;
    if (control and (short >= 126 or (opcode == .close and short == 1)))
        return error.InvalidWebSocketControlFrame;

    var offset: usize = 2;
    const unbounded: u64 = switch (short) {
        126 => blk: {
            offset = 4;
            if (source.len < offset) return null;
            const n = std.mem.readInt(u16, source[2..][0..2], .big);
            if (n < 126) return error.NonCanonicalWebSocketLength;
            break :blk n;
        },
        127 => blk: {
            offset = max_header_bytes;
            if (source.len < offset) return null;
            const n = std.mem.readInt(u64, source[2..][0..8], .big);
            if ((n >> 63) != 0 or n <= std.math.maxInt(u16)) return error.NonCanonicalWebSocketLength;
            break :blk n;
        },
        else => short,
    };
    if (unbounded > budget) return error.WebSocketFrameTooLarge;
    const body: usize = @intCast(unbounded);
    if (body > source.len - offset) return null;
    const end = offset + body;
    return .{
        .opcode = opcode,
        .final = final,
        .payload = source[offset..end],
        .consumed = end,
    };
}

test "bounded inbound frame parsing preserves the exact next untouched frame" {
    const t = std.testing;
    const first = "\x81\x05hello";
    const frames = first ++ "\x89\x02ok";
    for (0..first.len) |i| try t.expect((try takeServerFrame(frames[0..i], 125)) == null);
    const text = (try takeServerFrame(frames, 125)).?;
    try t.expectEqual(Opcode.text, text.opcode);
    try t.expect(text.final);
    try t.expectEqual(first.len, text.consumed);
    try t.expectEqualStrings("hello", text.payload);
    const next = (try takeServerFrame(frames[text.consumed..], 125)).?;
    try t.expectEqual(Opcode.ping, next.opcode);
    try t.expectEqualStrings("ok", next.payload);
    const empty = (try takeServerFrame("\x88\x00", 0)).?;
    try t.expectEqual(Opcode.close, empty.opcode);
    try t.expectEqual(@as(usize, 2), empty.consumed);
}

test "server lengths are minimal, big-endian, complete and bounded before body buffering" {
    const t = std.testing;
    var short: [4 + 126]u8 = @splat('p');
    short[0..4].* = .{ 0x81, 126, 0, 126 };
    try t.expect((try takeServerFrame(short[0..3], 126)) == null);
    try t.expect((try takeServerFrame(short[0 .. short.len - 1], 126)) == null);
    try t.expectError(error.WebSocketFrameTooLarge, takeServerFrame(short[0..4], 125));
    try t.expectEqual(@as(usize, 126), (try takeServerFrame(&short, 126)).?.payload.len);

    const extended = try t.allocator.alloc(u8, max_header_bytes + 65_536);
    defer t.allocator.free(extended);
    @memset(extended, 'x');
    @memcpy(extended[0..max_header_bytes], "\x81\x7f\x00\x00\x00\x00\x00\x01\x00\x00");
    try t.expect((try takeServerFrame(extended[0 .. max_header_bytes - 1], max_payload_bytes)) == null);
    try t.expectError(error.WebSocketFrameTooLarge, takeServerFrame(extended[0..max_header_bytes], 65_535));
    try t.expectEqual(@as(usize, 65_536), (try takeServerFrame(extended, max_payload_bytes)).?.payload.len);
    try t.expectError(error.NonCanonicalWebSocketLength, takeServerFrame("\x81\x7e\x00\x7d", 126));
    try t.expectError(error.NonCanonicalWebSocketLength, takeServerFrame("\x81\x7f\x00\x00\x00\x00\x00\x00\xff\xff", max_payload_bytes));
    try t.expectError(error.NonCanonicalWebSocketLength, takeServerFrame("\x81\x7f\x80\x00\x00\x00\x00\x00\x00\x00", max_payload_bytes));
}

test "inbound framing rejects forbidden controls, unnegotiated extensions and nontext data" {
    const t = std.testing;
    try t.expectError(error.MaskedWebSocketServerFrame, takeServerFrame("\x81\x80", 125));
    try t.expectError(error.UnsupportedWebSocketExtension, takeServerFrame("\xc1", 125));
    try t.expectError(error.UnsupportedWebSocketOpcode, takeServerFrame("\x82", 125));
    try t.expectError(error.UnsupportedWebSocketOpcode, takeServerFrame("\x8b", 125));
    try t.expectError(error.InvalidWebSocketControlFrame, takeServerFrame("\x09", 125));
    try t.expectError(error.InvalidWebSocketControlFrame, takeServerFrame("\x89\x7e", 125));
    try t.expectError(error.InvalidWebSocketControlFrame, takeServerFrame("\x88\x01", 125));
    try t.expectError(error.InvalidWebSocketFrameLimit, takeServerFrame("", max_payload_bytes + 1));
    const fragment = (try takeServerFrame("\x00\x02\xa9x", 125)).?;
    try t.expectEqual(Opcode.continuation, fragment.opcode);
    try t.expect(!fragment.final);
    try t.expectEqualSlices(u8, "\xa9x", fragment.payload);
}
