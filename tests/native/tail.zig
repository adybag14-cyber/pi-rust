//! Shared bounded terminal exit-tail capture and deterministic replay.
const std = @import("std");
const Case = @import("case.zig");
const proc = @import("process.zig");
const Io = std.Io;
pub const max_tail = 1024 * 1024;

const Deadline = struct {
    io: Io,
    end: Io.Clock.Timestamp,

    fn expired(deadline: Deadline) bool {
        return proc.expired(deadline.io, deadline.end);
    }
};

pub fn drain(ctx: *Case, output: *std.ArrayList(u8), source: anytype) !void {
    return drainWith(ctx.a, output, source, Deadline{ .io = ctx.io, .end = proc.now(ctx.io, 1000) });
}

/// Reader is nonblocking; null indicates EOF or no currently ready bytes.
/// Keep the held slave open; do not wait for EOF, retry the command, or sleep
/// to paper over missing output on fast-exiting child processes.
fn drainWith(a: std.mem.Allocator, output: *std.ArrayList(u8), reader: anytype, deadline: anytype) !void {
    var buf: [4096]u8 = undefined;
    var budget: usize = max_tail;
    while (!deadline.expired()) {
        const limit = @min(buf.len, budget + 1);
        const n = (try reader.receive(buf[0..limit])) orelse return;
        if (n == 0) return;
        if (n > limit or n > budget) return error.PtyTailLimit;
        try output.appendSlice(a, buf[0..n]);
        budget -= n;
    }
    return error.PtyTailTimeout;
}

pub fn replay(ctx: *Case) !void {
    const Replay = struct {
        chunks: []const []const u8,
        cursor: *usize,

        fn receive(s: @This(), dest: []u8) !?usize {
            if (s.cursor.* == s.chunks.len) return null;
            const chunk = s.chunks[s.cursor.*];
            try std.testing.expect(chunk.len <= dest.len);
            @memcpy(dest[0..chunk.len], chunk);
            s.cursor.* += 1;
            return chunk.len;
        }
    };
    const Flood = struct {
        burst: usize,
        fn receive(s: @This(), dst: []u8) !?usize {
            const n = @min(s.burst, dst.len);
            @memset(dst[0..n], 'x');
            return n;
        }
    };
    const Fail = struct {
        fn receive(_: @This(), _: []u8) !?usize {
            return error.FixtureReadFailed;
        }
    };
    const Clock = struct {
        count: *usize,
        max: usize,

        fn expired(now: @This()) bool {
            defer now.count.* += 1;
            return now.count.* >= now.max;
        }
    };
    const Never = struct {
        fn expired(_: @This()) bool {
            return false;
        }
    };

    var captured: std.ArrayList(u8) = .empty;
    try captured.appendSlice(ctx.a, "Filter: 4o-mini/open");
    var pos: usize = 0;
    const block = [_]u8{'x'} ** 4096;
    try drainWith(ctx.a, &captured, Replay{
        .chunks = &.{ "ai\r\n", &block, "Model: gpt-4o-mini\r\n", "\x1b[?1049l" },
        .cursor = &pos,
    }, Never{});
    try std.testing.expectEqualStrings(
        "Filter: 4o-mini/openai\r\n" ++ block ++ "Model: gpt-4o-mini\r\n\x1b[?1049l",
        captured.items,
    );
    const size = captured.items.len;
    try drainWith(ctx.a, &captured, Flood{ .burst = 0 }, Never{});
    try std.testing.expectEqual(size, captured.items.len);

    captured.clearRetainingCapacity();
    try std.testing.expectError(error.PtyTailLimit, drainWith(ctx.a, &captured, Flood{ .burst = 4096 }, Never{}));
    var ticks: usize = 0;
    captured.clearRetainingCapacity();
    try std.testing.expectError(error.PtyTailTimeout, drainWith(ctx.a, &captured, Flood{ .burst = 1 }, Clock{ .count = &ticks, .max = 2 }));
    try std.testing.expectError(error.FixtureReadFailed, drainWith(ctx.a, &captured, Fail{}, Never{}));
}
