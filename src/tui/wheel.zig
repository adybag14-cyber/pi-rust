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
    burst: u8 = 1,
    const burst_interval_ms = 45;
    const max_burst = 6;

    pub fn lines(self: *Scroller, preference: Preference, motion: Motion, now_ms: ?i64, accelerate: bool) usize {
        var step: usize = 1;
        switch (preference) {
            .lines => |fixed| step = std.math.clamp(@as(usize, fixed), 1, 100),
            .auto => {
                var same_burst = false;
                if (accelerate and self.last_direction == motion.direction) {
                    if (now_ms) |now| {
                        if (self.last_ms) |last| same_burst = now >= last and now -| last <= burst_interval_ms;
                    }
                }
                self.burst = if (same_burst) @min(self.burst + 1, max_burst) else 1;
                step = self.burst;
            },
        }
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

test "wheel bursts reset on time or direction changes and never exceed fixed bounds" {
    const t = std.testing;
    const down: Motion = .{ .direction = .down, .alt = false };
    const up: Motion = .{ .direction = .up, .alt = true };
    var s: Scroller = .{};
    for (0..12) |i| {
        try t.expectEqual(@min(i + 1, 6), s.lines(.auto, down, @intCast(i * 4), true));
    }
    try t.expectEqual(@as(usize, 5), s.lines(.auto, up, 51, true));
    try t.expectEqual(@as(usize, 5), s.lines(.auto, up, 220, true));
    try t.expectEqual(@as(usize, 5), s.lines(.auto, up, 224, false));
    try t.expectEqual(@as(usize, 500), s.lines(.{ .lines = 100 }, up, null, true));
    try t.expectEqual(@as(usize, 3), s.lines(.{ .lines = 3 }, down, null, true));
}
