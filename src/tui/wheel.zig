//! Narrow, display-only xterm SGR wheel handling for our transcript view.
//! Other mouse reports never become clicks, text or actions.
const std = @import("std");

pub const Preference = union(enum) {
    auto,
    lines: u8,
};

pub const Direction = enum { up, down };

pub const Motion = struct {
    direction: Direction,
    alt: bool,
};

fn number(comptime T: type, digits: []const u8) ?T {
    if (digits.len == 0 or digits.len > 4) return null;
    for (digits) |c| if (c < '0' or c > '9') return null;
    return std.fmt.parseInt(T, digits, 10) catch null;
}

/// Accept only SGR wheel reports with positive coordinates; release packets,
/// click/drag and different modifier combinations are inert.
pub fn parse(sequence: []const u8) ?Motion {
    if (sequence.len < 7 or sequence[0] != '<' or sequence[sequence.len - 1] != 'M')
        return null;
    var fields = std.mem.splitScalar(u8, sequence[1 .. sequence.len - 1], ';');
    const code = number(u8, fields.next() orelse return null) orelse return null;
    const column = number(u16, fields.next() orelse return null) orelse return null;
    const row = number(u16, fields.next() orelse return null) orelse return null;
    if (column == 0 or row == 0 or fields.next() != null) return null;
    return switch (code) {
        64, 72 => .{ .direction = .up, .alt = code == 72 },
        65, 73 => .{ .direction = .down, .alt = code == 73 },
        else => null,
    };
}

pub const Scroller = struct {
    last_direction: ?Direction = null,
    last_ms: ?i64 = null,
    average_gap: ?f64 = null,
    carry: f64 = 0,

    const high_resolution_gap_ms = 5;
    const gesture_gap_ms = 200;
    const reference_gap_ms: f64 = 100;
    const max_auto_lines = 6;

    fn restartCadence(self: *Scroller) usize {
        self.average_gap = null;
        self.carry = 0;
        return 1;
    }

    fn autoLines(self: *Scroller, direction: Direction, now_ms: ?i64, accelerate: bool) usize {
        const now = now_ms orelse return self.restartCadence();
        const last = self.last_ms orelse return self.restartCadence();
        if (!accelerate or self.last_direction != direction or now < last) return self.restartCadence();
        const gap = now -| last;
        if (gap > gesture_gap_ms) return self.restartCadence();
        // Keep high-resolution packets single-step without altering cadence or carry.
        if (gap < high_resolution_gap_ms) return 1;

        const sample: f64 = @floatFromInt(gap);
        const average = if (self.average_gap) |previous| (previous + sample) / 2 else sample;
        self.average_gap = average;
        const total = @min(@as(f64, max_auto_lines), @max(1, reference_gap_ms / average)) + self.carry;
        const whole: usize = @intFromFloat(total);
        self.carry = total - @as(f64, @floatFromInt(whole));
        // Floating point addition must not round a carried fraction up past the cap.
        return @min(whole, max_auto_lines);
    }

    pub fn lines(self: *Scroller, preference: Preference, motion: Motion, now_ms: ?i64, accelerate: bool) usize {
        const step: usize = switch (preference) {
            .lines => |fixed| std.math.clamp(@as(usize, fixed), 1, 100),
            .auto => self.autoLines(motion.direction, now_ms, accelerate),
        };
        self.last_direction = motion.direction;
        self.last_ms = now_ms;
        return step * @as(usize, if (motion.alt) 5 else 1);
    }
};

test "transcript wheel accepts only bounded SGR wheel reports and exact supported modifiers" {
    const t = std.testing;
    try t.expectEqual(Motion{ .direction = .up, .alt = false }, parse("<64;40;12M").?);
    try t.expectEqual(Motion{ .direction = .down, .alt = true }, parse("<73;1;9999M").?);
    for ([_][]const u8{ "", "<64;0;12M", "<64;+2;12M", "<65;00000;12M", "<64;14;0M", "<65;20;4m", "<0;20;4M", "<32;20;4M", "<69;20;4M", "<65;20;4;5M", "<65;20M" }) |invalid|
        try t.expect(parse(invalid) == null);
}

test "automatic transcript wheel smooths timed gestures and carries only fractional lines" {
    const t = std.testing;
    const down: Motion = .{ .direction = .down, .alt = false };
    const up_alt: Motion = .{ .direction = .up, .alt = true };
    for ([_]i64{ 5, 20, 50, 100 }, [_]usize{ 6, 5, 2, 1 }) |gap, expected| {
        var wheel: Scroller = .{};
        try t.expectEqual(@as(usize, 1), wheel.lines(.auto, down, 0, true));
        for (1..8) |i| {
            const at = gap * @as(i64, @intCast(i));
            try t.expectEqual(expected, wheel.lines(.auto, down, at, true));
        }
    }

    var mixed: Scroller = .{};
    // 20 ms gives five. Averaging in a 60 ms gap gives 40 ms: two plus a half.
    // The 4 ms packet only advances the clock. At the next 40 ms, carry gives three.
    for ([_]i64{ 1000, 1020, 1080, 1084, 1124 }, [_]usize{ 1, 5, 2, 1, 3 }) |at, expected|
        try t.expectEqual(expected, mixed.lines(.auto, down, at, true));

    var paused: Scroller = .{};
    // Exactly 200 ms remains in the same gesture; 201 ms resets it.
    for ([_]i64{ 0, 20, 220, 240, 441, 461 }, [_]usize{ 1, 5, 1, 1, 1, 5 }) |at, expected|
        try t.expectEqual(expected, paused.lines(.auto, down, at, true));

    var uncertain: Scroller = .{};
    for ([_]struct { at: ?i64, expected: usize, accelerate: bool = true }{
        .{ .at = 0, .expected = 1 },
        .{ .at = 20, .expected = 5 },
        .{ .at = null, .expected = 1 },
        .{ .at = 40, .expected = 1 },
        .{ .at = 60, .expected = 5 },
        .{ .at = 50, .expected = 1 },
        .{ .at = 70, .expected = 5 },
        .{ .at = 80, .expected = 1, .accelerate = false },
        .{ .at = 140, .expected = 1 },
        .{ .at = 200, .expected = 2 },
    }) |sample|
        try t.expectEqual(sample.expected, uncertain.lines(.auto, down, sample.at, sample.accelerate));
    try t.expectEqual(@as(usize, 5), uncertain.lines(.auto, up_alt, 220, true));
    try t.expectEqual(@as(usize, 25), uncertain.lines(.auto, up_alt, 240, true));
    try t.expectEqual(@as(usize, 1), uncertain.lines(.{ .lines = 0 }, down, null, true));
    try t.expectEqual(@as(usize, 500), uncertain.lines(.{ .lines = 255 }, up_alt, null, true));
}

test "wheel bursts reset on time or direction changes and never exceed fixed bounds" {
    const t = std.testing;
    const down: Motion = .{ .direction = .down, .alt = false };
    const up: Motion = .{ .direction = .up, .alt = true };
    var s: Scroller = .{};
    for (0..12) |i| {
        try t.expectEqual(@as(usize, 1), s.lines(.auto, down, @intCast(i * 4), true));
    }
    try t.expectEqual(@as(usize, 5), s.lines(.auto, up, 51, true));
    try t.expectEqual(@as(usize, 5), s.lines(.auto, up, 220, true));
    try t.expectEqual(@as(usize, 5), s.lines(.auto, up, 224, false));
    try t.expectEqual(@as(usize, 500), s.lines(.{ .lines = 100 }, up, null, true));
    try t.expectEqual(@as(usize, 3), s.lines(.{ .lines = 3 }, down, null, true));
}
