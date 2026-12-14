//! An already-closed owned output pipe is a hard stop before dispatch.
const std = @import("std");
const builtin = @import("builtin");
const Case = @import("case.zig");
const proc = @import("process.zig");
const Io = std.Io;
const File = Io.File;
const windows = std.os.windows;

extern "kernel32" fn CreatePipe(reader: *windows.HANDLE, writer: *windows.HANDLE, attributes: ?*const anyopaque, size: u32) callconv(.winapi) i32;
extern "c" fn pipe(fds: *[2]c_int) c_int;

pub const cases = .{.{ "test_broken_output_stops_tool_dispatch_and_never_redirects_private_output", closedOutput }};

fn brokenPipe() !struct { source: File, sink: File } {
    if (builtin.os.tag == .windows) {
        var read: windows.HANDLE = undefined;
        var write: windows.HANDLE = undefined;
        if (CreatePipe(&read, &write, null, 0) == 0) return error.FixturePipe;
        return .{ .source = .{ .handle = read, .flags = .{ .nonblocking = false } }, .sink = .{ .handle = write, .flags = .{ .nonblocking = false } } };
    }
    var fds: [2]c_int = undefined;
    if (pipe(&fds) != 0) return error.FixturePipe;
    return .{ .source = .{ .handle = fds[0], .flags = .{ .nonblocking = false } }, .sink = .{ .handle = fds[1], .flags = .{ .nonblocking = false } } };
}

fn observe(ctx: *Case, args: []const []const u8) !struct { term: std.process.Child.Term, stderr: []const u8 } {
    const io = ctx.io;
    const handles = try brokenPipe();
    var source: ?File = handles.source;
    defer if (source) |end| end.close(io);
    if (builtin.os.tag != .windows) {
        source.?.close(io);
        source = null;
    }
    defer handles.sink.close(io);
    var child = try std.process.spawn(io, .{
        .argv = args,
        .cwd = .{ .path = ctx.root },
        .environ_map = &ctx.env,
        .stdin = if (builtin.os.tag == .windows) .pipe else .ignore,
        .stdout = .{ .file = handles.sink },
        .stderr = .pipe,
        .create_no_window = true,
    });
    defer proc.cleanup(&child, io);
    if (builtin.os.tag == .windows) {
        // Windows may reject an attempt to duplicate an already broken
        // pipe into a child. In that case the dummy input remains blocked
        // until after the inherited stdout pipe has no reader.
        source.?.close(io);
        source = null;
        const input = child.stdin orelse return error.MissingFixtureInputPipe;
        input.writeStreamingAll(io, "private-input-value\n") catch |err| switch (err) {
            error.BrokenPipe => {},
            else => return err,
        };
        input.close(io);
        child.stdin = null;
    }

    var storage: Io.File.MultiReader.Buffer(1) = undefined;
    var capture: Io.File.MultiReader = undefined;
    capture.init(ctx.a, io, storage.toStreams(), &.{child.stderr.?});
    defer {
        proc.terminate(&child);
        capture.deinit();
    }
    const deadline = proc.now(io, 10_000);
    while (!proc.expired(io, deadline)) {
        capture.fill(4096, .{ .deadline = deadline }) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (capture.reader(0).buffered().len > 64 * 1024) return error.OverlongDiagnostic;
    } else return error.Timeout;
    try capture.checkAnyError();
    while (!proc.expired(io, deadline)) {
        if (try proc.reap(&child, io)) |term| return .{ .term = term, .stderr = try capture.toOwnedSlice(0) };
        try Io.sleep(io, .fromMilliseconds(2), .awake);
    }
    return error.Timeout;
}

fn closedOutput(ctx: *Case) !void {
    try ctx.answersValue(.{
        .{ .chunks = .{"private-turn-value"}, .tool_calls = .{.{ .id = "c", .name = "write", .arguments = .{ .path = "must-not-exist", .content = "x" } }} },
        .{ .content = "finished" },
    });
    const script = try ctx.path("answers.json");
    const lead: []const []const u8 = &.{ ctx.binary, "--offline", "--mock-script", script, "--no-session", "--tools", "write" };
    for ([_][]const []const u8{
        &.{ "--mode", "json" },
        &.{ "--mode", "json", "--event-format", "pi" },
        &.{ "-p", "--verbose" },
        &.{ "-p", "--stream" },
        &.{ "-p", "--stream", "--request-timeout-ms", "2000" },
    }) |extra| {
        const positional: []const []const u8 = if (builtin.os.tag == .windows) &.{} else &.{"private-input-value"};
        const args = try std.mem.concat(ctx.a, []const u8, &.{ lead, extra, positional });
        const result = try observe(ctx, args);
        try std.testing.expect(result.term != .exited or result.term.exited != 0);
        try std.testing.expect(!(try ctx.exists("must-not-exist")));
        try Case.absent(result.stderr, "private-turn-value");
        try Case.absent(result.stderr, "private-input-value");
        try Case.absent(try std.ascii.allocLowerString(ctx.a, result.stderr), "panic");
    }
}
