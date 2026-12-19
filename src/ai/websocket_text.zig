//! Bounded text message assembly over already decoded WebSocket frames.
//! No timers, dispatch, network, credential handling or protocol output.
const std = @import("std");
const framing = @import("websocket_frame.zig");

pub const max_message_bytes = 2 * 1024 * 1024;
pub const max_fragments = 128;

pub const Event = union(enum) {
    awaiting_text,
    text: []const u8,
    ping: []const u8,
    pong,
    closed: ?u16,
};

pub const ReceiveError = error{
    InvalidWebSocketMessageBuffer,
    WebSocketReceiverFinished,
    WebSocketFrameAfterFragmentStart,
    UnexpectedWebSocketContinuation,
    TooManyWebSocketTextFragments,
    WebSocketTextTooLarge,
    WebSocketInputAliasesMessageBuffer,
    InvalidWebSocketTextUtf8,
    InvalidWebSocketTextControl,
    InvalidWebSocketCloseCode,
    InvalidWebSocketCloseReason,
    InterruptedWebSocketText,
    WebSocketClosedWithoutHandshake,
};

pub const Receiver = struct {
    storage: []u8,
    used: usize = 0,
    fragments: usize = 0,
    state: enum { ready, fragmented, closed, failed } = .ready,

    pub fn init(storage: []u8) ReceiveError!Receiver {
        if (storage.len == 0 or storage.len > max_message_bytes) return error.InvalidWebSocketMessageBuffer;
        return .{ .storage = storage };
    }

    /// A returned message borrows the caller's storage until the next
    /// receive. A ping simply borrows its frame body; no output is sent.
    /// Rejection is terminal: a later prefix cannot finish rejected data.
    pub fn receive(self: *Receiver, frame: framing.Frame) ReceiveError!Event {
        if (self.state == .closed or self.state == .failed) return error.WebSocketReceiverFinished;
        errdefer {
            self.state = .failed;
            self.used = 0;
            self.fragments = 0;
        }
        switch (frame.opcode) {
            .ping, .pong, .close => {
                if (!frame.final or frame.payload.len > 125) return error.InvalidWebSocketTextControl;
                switch (frame.opcode) {
                    .ping => return .{ .ping = frame.payload },
                    .pong => return .pong,
                    .close => {
                        const code = try closeCode(frame.payload);
                        self.state = .closed;
                        self.used = 0;
                        self.fragments = 0;
                        // Reason strings are never surfaced or logged here.
                        return .{ .closed = code };
                    },
                    else => unreachable,
                }
            },
            .text => {
                if (self.state != .ready) return error.WebSocketFrameAfterFragmentStart;
                self.used = 0;
                self.fragments = 0;
            },
            .continuation => if (self.state != .fragmented) return error.UnexpectedWebSocketContinuation,
        }
        if (self.fragments == max_fragments) return error.TooManyWebSocketTextFragments;
        self.fragments += 1;
        if (frame.payload.len > framing.max_payload_bytes or frame.payload.len > self.storage.len - self.used)
            return error.WebSocketTextTooLarge;
        if (overlap(self.storage, frame.payload)) return error.WebSocketInputAliasesMessageBuffer;
        @memcpy(self.storage[self.used..][0..frame.payload.len], frame.payload);
        self.used += frame.payload.len;
        if (!frame.final) {
            self.state = .fragmented;
            return .awaiting_text;
        }
        const text = self.storage[0..self.used];
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidWebSocketTextUtf8;
        self.state = .ready;
        self.fragments = 0;
        return .{ .text = text };
    }

    /// Only an actual received close is orderly. A truncated message cannot
    /// become a completed application event merely because input ended.
    pub fn endInput(self: *Receiver) ReceiveError!void {
        const previous = self.state;
        if (previous == .closed) return;
        self.state = .failed;
        self.used = 0;
        self.fragments = 0;
        return switch (previous) {
            .ready => error.WebSocketClosedWithoutHandshake,
            .fragmented => error.InterruptedWebSocketText,
            .failed => error.WebSocketReceiverFinished,
            .closed => unreachable,
        };
    }
};

fn overlap(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    const left = @intFromPtr(a.ptr);
    const right = @intFromPtr(b.ptr);
    return if (left <= right) right - left < a.len else left - right < b.len;
}

fn closeCode(bytes: []const u8) ReceiveError!?u16 {
    if (bytes.len == 0) return null;
    if (bytes.len == 1) return error.InvalidWebSocketTextControl;
    const status = std.mem.readInt(u16, bytes[0..2], .big);
    switch (status) {
        1000...1003, 1007...1009, 1011...1014, 3000...4999 => {},
        else => return error.InvalidWebSocketCloseCode,
    }
    if (!std.unicode.utf8ValidateSlice(bytes[2..])) return error.InvalidWebSocketCloseReason;
    return status;
}

fn fixture(opcode: framing.Opcode, final: bool, payload: []const u8) framing.Frame {
    return .{ .opcode = opcode, .final = final, .payload = payload, .consumed = 0 };
}

test "WebSocket text fragmentation waits for complete UTF-8 while allowing bounded controls" {
    const t = std.testing;
    var mem: [32]u8 = undefined;
    var rx = try Receiver.init(&mem);
    try t.expect((try rx.receive(fixture(.text, false, "sun \xe2"))) == .awaiting_text);
    const ping = try rx.receive(fixture(.ping, true, "owned"));
    try t.expectEqualStrings("owned", ping.ping);
    try t.expect((try rx.receive(fixture(.continuation, false, "\x98"))) == .awaiting_text);
    const final = try rx.receive(fixture(.continuation, true, "\x80"));
    try t.expectEqualStrings("sun ☀", final.text);
    try t.expect((try rx.receive(fixture(.pong, true, ""))) == .pong);
    try t.expectEqualStrings("", (try rx.receive(fixture(.text, true, ""))).text);
    try t.expectEqual(@as(?u16, 1000), (try rx.receive(fixture(.close, true, "\x03\xe8private reason"))).closed);
    try rx.endInput();
    try t.expectError(error.WebSocketReceiverFinished, rx.receive(fixture(.text, true, "late")));
}

test "receiver paths reject interleaved text, excess fragments, invalid UTF-8 and truncated input" {
    const t = std.testing;
    var mem: [8]u8 = undefined;
    var rx = try Receiver.init(&mem);
    try t.expectError(error.UnexpectedWebSocketContinuation, rx.receive(fixture(.continuation, true, "no start")));
    try t.expectError(error.WebSocketReceiverFinished, rx.receive(fixture(.text, true, "late")));
    rx = try Receiver.init(&mem);
    try t.expect((try rx.receive(fixture(.text, false, "owned"))) == .awaiting_text);
    try t.expectError(error.WebSocketFrameAfterFragmentStart, rx.receive(fixture(.text, true, "wrong type")));
    rx = try Receiver.init(&mem);
    try t.expect((try rx.receive(fixture(.text, false, ""))) == .awaiting_text);
    for (1..max_fragments) |_| try t.expect((try rx.receive(fixture(.continuation, false, ""))) == .awaiting_text);
    try t.expectError(error.TooManyWebSocketTextFragments, rx.receive(fixture(.continuation, true, "")));
    rx = try Receiver.init(&mem);
    try t.expectError(error.InvalidWebSocketTextUtf8, rx.receive(fixture(.text, true, "\xe2\x98")));
    rx = try Receiver.init(&mem);
    try t.expect((try rx.receive(fixture(.text, false, "12345"))) == .awaiting_text);
    try t.expectError(error.WebSocketTextTooLarge, rx.receive(fixture(.continuation, true, "6789")));
    rx = try Receiver.init(&mem);
    try t.expect((try rx.receive(fixture(.text, false, "abc"))) == .awaiting_text);
    try t.expectError(error.InterruptedWebSocketText, rx.endInput());
}

test "ambiguous close reasons, reserved codes and aliased buffers are not released" {
    const t = std.testing;
    var mem: [16]u8 = @splat(0);
    var rx = try Receiver.init(&mem);
    try t.expectError(error.InvalidWebSocketCloseCode, rx.receive(fixture(.close, true, "\x03\xee")));
    rx = try Receiver.init(&mem);
    try t.expectError(error.InvalidWebSocketCloseReason, rx.receive(fixture(.close, true, "\x03\xe8\xff")));
    rx = try Receiver.init(&mem);
    try t.expectError(error.WebSocketInputAliasesMessageBuffer, rx.receive(fixture(.text, true, mem[1..3])));
    rx = try Receiver.init(&mem);
    try t.expectError(error.WebSocketClosedWithoutHandshake, rx.endInput());
    rx = try Receiver.init(&mem);
    try t.expect((try rx.receive(fixture(.text, false, "no result"))) == .awaiting_text);
    try t.expectEqual(@as(?u16, null), (try rx.receive(fixture(.close, true, ""))).closed);
}
