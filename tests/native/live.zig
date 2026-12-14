//! Bounded asynchronous pipe driver for explicit streaming/RPC receipts.
const std = @import("std");
const Case = @import("case.zig");
const proc = @import("process.zig");
const Io = std.Io;
const Child = std.process.Child;

const Live = @This();
const total_limit = 4 * 1024 * 1024;
// Every live fixture sends a few known JSON lines. Staying under the minimum
// supported pipe buffer also avoids waiting on a client that stopped reading.
const stdin_limit = 3000;

ctx: *Case,
child: Child,
storage: Io.File.MultiReader.Buffer(2) = undefined,
capture: Io.File.MultiReader = undefined,
deadline: Io.Clock.Timestamp,
next_stdout: usize = 0,
submitted_bytes: usize = 0,
eof: bool = false,
finished: bool = false,

pub fn open(live: *Live, ctx: *Case, args: []const []const u8, mock: bool, timeout_ms: i64) !void {
    if (timeout_ms < 1 or timeout_ms > 20000) return error.InvalidFixtureDeadline;
    if (!mock) try Case.validateDirect(args);
    var all: std.ArrayList([]const u8) = .empty;
    try all.append(ctx.a, ctx.binary);
    if (mock) try all.appendSlice(ctx.a, &.{ "--offline", "--mock-script", try ctx.path("answers.json") });
    try all.appendSlice(ctx.a, args);
    const child = try std.process.spawn(ctx.io, .{
        .argv = all.items,
        .cwd = .{ .path = ctx.root },
        .environ_map = &ctx.env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .create_no_window = true,
    });
    live.* = .{ .ctx = ctx, .child = child, .deadline = proc.now(ctx.io, timeout_ms) };
    live.capture.init(ctx.a, ctx.io, live.storage.toStreams(), &.{ child.stdout.?, child.stderr.? });
}

pub fn closeInput(live: *Live) void {
    if (live.child.stdin) |file| file.close(live.ctx.io);
    live.child.stdin = null;
}

pub fn send(live: *Live, bytes: []const u8) !void {
    if (bytes.len == 0 or bytes.len > stdin_limit - live.submitted_bytes or proc.expired(live.ctx.io, live.deadline))
        return error.LiveFixtureInputBudget;
    try (live.child.stdin orelse return error.FixtureInputClosed).writeStreamingAll(live.ctx.io, bytes);
    live.submitted_bytes += bytes.len;
}

fn batch(live: *Live) !void {
    if (live.eof) return;
    if (proc.expired(live.ctx.io, live.deadline)) return error.Timeout;
    live.capture.fill(4096, .{ .deadline = live.deadline }) catch |err| switch (err) {
        error.EndOfStream => {
            live.eof = true;
            try live.capture.checkAnyError();
            return;
        },
        else => return err,
    };
    for (0..2) |n| {
        if (live.capture.reader(n).buffered().len > total_limit) return error.StreamTooLong;
    }
}

pub fn take(live: *Live, n: usize) ![]const u8 {
    if (n == 0 or n > total_limit or live.next_stdout > total_limit - n) return error.InvalidReadBudget;
    while (true) {
        const available = live.capture.reader(0).buffered();
        if (available.len >= live.next_stdout + n) {
            const begin = live.next_stdout;
            live.next_stdout += n;
            return live.ctx.a.dupe(u8, available[begin..live.next_stdout]);
        }
        if (live.eof) return error.EarlyEof;
        try live.batch();
    }
}

pub fn row(live: *Live) !?Case.Json {
    while (true) {
        const remainder = live.capture.reader(0).buffered()[live.next_stdout..];
        if (std.mem.indexOfScalar(u8, remainder, '\n')) |end| {
            const copy = try live.ctx.a.dupe(u8, remainder[0..end]);
            live.next_stdout += end + 1;
            return try live.ctx.parse(copy);
        }
        if (live.eof) {
            if (remainder.len != 0) return error.IncompleteJsonLine;
            return null;
        }
        try live.batch();
    }
}

pub fn through(live: *Live, key: []const u8, marker: []const u8) !Case.Json {
    while (try live.row()) |event| {
        if (event != .object) return error.ExpectedJsonObject;
        const tag = event.object.get(key) orelse continue;
        if (tag == .string and Case.eql(tag.string, marker)) return event;
    }
    return error.ExpectedLiveEvent;
}

pub fn finish(live: *Live) !proc.Output {
    if (live.finished) return error.AlreadyFinished;
    live.closeInput();
    while (!live.eof) try live.batch();
    while (!proc.expired(live.ctx.io, live.deadline)) {
        if (try proc.reap(&live.child, live.ctx.io)) |term| {
            const out = try live.capture.toOwnedSlice(0);
            errdefer live.ctx.a.free(out);
            const err = try live.capture.toOwnedSlice(1);
            errdefer live.ctx.a.free(err);
            live.finished = true;
            return .{ .stdout = out, .stderr = err, .term = term };
        }
        try Io.sleep(live.ctx.io, .fromMilliseconds(2), .awake);
    }
    return error.ChildWaitTimeout;
}

pub fn release(live: *Live) void {
    // Same order as the batch driver: interrupt our exact process first,
    // let its private pipe operations complete, then close/reap handles.
    proc.terminate(&live.child);
    live.capture.deinit();
    proc.cleanup(&live.child, live.ctx.io);
}
