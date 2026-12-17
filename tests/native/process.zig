//! Bounded subprocess helpers for owned offline integration fixtures.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Child = std.process.Child;
const windows = std.os.windows;

// Used only on POSIX test hosts with linked libc. WNOHANG is 1 on both
// supported POSIX systems. We use the exact created PID, never a name/group.
extern "c" fn waitpid(pid: std.posix.pid_t, status: *c_int, options: c_int) std.posix.pid_t;
extern "c" fn kill(pid: std.posix.pid_t, sig: c_int) c_int;

pub fn now(io: Io, milliseconds: i64) Io.Clock.Timestamp {
    return .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(milliseconds) });
}

pub fn expired(io: Io, deadline: Io.Clock.Timestamp) bool {
    return deadline.durationFromNow(io).raw.nanoseconds <= 0;
}

pub fn reap(child: *Child, io: Io) !?Child.Term {
    const id = child.id orelse return error.AlreadyReaped;
    switch (builtin.os.tag) {
        .windows => {
            const zero: windows.LARGE_INTEGER = 0;
            return switch (windows.ntdll.NtWaitForSingleObject(id, .FALSE, &zero)) {
                .WAIT_0 => try child.wait(io),
                .TIMEOUT => null,
                else => |status| windows.unexpectedStatus(status),
            };
        },
        .linux, .macos => {
            var status: c_int = 0;
            while (true) {
                const rc = waitpid(id, &status, 1);
                if (rc == 0) return null;
                switch (std.posix.errno(rc)) {
                    .INTR => continue,
                    .SUCCESS => {
                        if (rc != id) return error.UnexpectedWaitResult;
                        // POSIX waitpid already reaped the child; calling
                        // std.process.Child.wait again would reap twice.
                        child.id = null;
                        close(&child.stdin, io);
                        close(&child.stdout, io);
                        close(&child.stderr, io);
                        const raw: u32 = @bitCast(status);
                        const signal = raw & 0x7f;
                        return if (signal == 0)
                            .{ .exited = @truncate(raw >> 8) }
                        else if (signal != 0x7f)
                            .{ .signal = @enumFromInt(signal) }
                        else
                            .{ .unknown = raw };
                    },
                    else => |err| return std.posix.unexpectedErrno(err),
                }
            }
        },
        else => return error.UnsupportedHost,
    }
}

fn close(file: *?Io.File, io: Io) void {
    if (file.*) |open| open.close(io);
    file.* = null;
}

pub fn terminate(child: *const Child) void {
    if (child.id) |id| switch (builtin.os.tag) {
        .windows => _ = windows.ntdll.NtTerminateProcess(id, .SUCCESS),
        .linux, .macos => _ = kill(id, 9),
        else => {},
    };
}

pub fn cleanup(child: *Child, io: Io) void {
    const owned = child.id orelse return;
    switch (builtin.os.tag) {
        .linux, .macos => {
            // Tests may hang or run the terminal in raw mode. Don't let an
            // ignored SIGTERM prevent teardown; SIGKILL applies only to this
            // unreaped process that the harness itself created.
            while (kill(owned, 9) != 0) {
                if (std.posix.errno(@as(c_int, -1)) != .INTR) break;
            }
            _ = child.wait(io) catch {};
        },
        else => child.kill(io),
    }
}

pub const Output = struct {
    stdout: []const u8,
    stderr: []const u8,
    term: Child.Term,
};

pub const Options = struct {
    cwd: []const u8,
    argv: []const []const u8,
    environ: *const std.process.Environ.Map,
    stdin: std.process.SpawnOptions.StdIo = .ignore,
    timeout_ms: i64 = 20_000,
    each_limit: usize = 4 * 1024 * 1024,
    create_no_window: bool = true,
};

pub fn collect(a: std.mem.Allocator, io: Io, options: Options) !Output {
    const deadline = now(io, options.timeout_ms);
    var child = try std.process.spawn(io, .{
        .cwd = .{ .path = options.cwd },
        .argv = options.argv,
        .environ_map = options.environ,
        .stdin = options.stdin,
        .stdout = .pipe,
        .stderr = .pipe,
        .create_no_window = options.create_no_window,
    });
    defer cleanup(&child, io);
    var buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var multi: Io.File.MultiReader = undefined;
    multi.init(a, io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer {
        // End the exact spawned child before canceling pending pipe reads, but
        // leave its read handles open until the batch has been canceled.
        // In particular, Windows pipe cancellation can wait on a live writer.
        terminate(&child);
        multi.deinit();
    }

    // A single absolute deadline is shared across reads, not reset on each
    // chunk. Capture both pipes so a noisy stderr cannot block stdout.
    while (!expired(io, deadline)) {
        multi.fill(4096, .{ .deadline = deadline }) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (multi.reader(0).buffered().len > options.each_limit or multi.reader(1).buffered().len > options.each_limit)
            return error.StreamTooLong;
    } else return error.Timeout;
    try multi.checkAnyError();

    // No new pipes remain, but a child may explicitly close standard streams
    // and keep running. Never call an unbounded wait on an unready process.
    while (!expired(io, deadline)) {
        if (try reap(&child, io)) |term| {
            const out = try multi.toOwnedSlice(0);
            errdefer a.free(out);
            const err = try multi.toOwnedSlice(1);
            errdefer a.free(err);
            if (out.len > options.each_limit or err.len > options.each_limit) return error.StreamTooLong;
            return .{ .stdout = out, .stderr = err, .term = term };
        }
        try Io.sleep(io, .fromMilliseconds(2), .awake);
    }
    return error.ChildWaitTimeout;
}
