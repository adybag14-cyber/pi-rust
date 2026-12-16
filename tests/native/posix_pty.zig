//! PTY test driver for Linux and macOS. No user terminal is touched.
const std = @import("std");
const builtin = @import("builtin");
const proc = @import("process.zig");
const Case = @import("case.zig");
const tail = @import("tail.zig");
const driving = @import("terminal_drive.zig");
const Io = std.Io;
const Term = std.process.Child.Term;
const linux = builtin.os.tag == .linux;

extern "c" fn openpty(master: *c_int, slave: *c_int, name: ?[*]u8, settings: ?*const std.posix.termios, size: ?*const std.posix.winsize) c_int;
extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
extern "c" fn fcntl(fd: c_int, command: c_int, ...) c_int;
extern "c" fn tcgetattr(fd: c_int, settings: *std.posix.termios) c_int;
extern "c" fn read(fd: c_int, buf: [*]u8, capacity: usize) isize;
extern "c" fn write(fd: c_int, buf: [*]const u8, capacity: usize) isize;

const get_flags = 3;
const set_flags = 4;
const nonblocking = if (linux) 0x800 else 0x4;
const fionread = if (linux) 0x541b else 0x4004667f;
// Some toolchain libc facades omit the setter even though the getter is
// present. The fallback is used only by the owned PTY fixture: Linux UAPI
// TIOCSWINSZ or Darwin _IOW('t', 103, struct winsize) with an eight-byte ABI.
const set_winsize: c_ulong = if (@hasDecl(std.posix.T, "IOCSWINSZ"))
    std.posix.T.IOCSWINSZ
else if (linux)
    0x5414
else
    0x80087467;
const output_cap = 1024 * 1024;

const Pty = struct {
    master: Io.File,
    slave: Io.File,

    fn open() !Pty {
        var master: c_int = undefined;
        var slave: c_int = undefined;
        const size: std.posix.winsize = .{ .row = 24, .col = 80, .xpixel = 0, .ypixel = 0 };
        if (openpty(&master, &slave, null, null, &size) != 0) return error.PtyCreateFailed;
        return .{
            .master = .{ .handle = master, .flags = .{ .nonblocking = false } },
            .slave = .{ .handle = slave, .flags = .{ .nonblocking = false } },
        };
    }

    fn close(pty: Pty, io: Io) void {
        pty.master.close(io);
        pty.slave.close(io);
    }
};

fn settings(fd: c_int) !std.posix.termios {
    if (builtin.os.tag == .macos) {
        // XNU defers ICANON restoration through PENDIN. Checking FIONREAD
        // settles that line-discipline update without reading/flushing input.
        var pending: c_int = 0;
        if (ioctl(fd, fionread, &pending) != 0) return error.PtyFionreadFailed;
    }
    var value = std.mem.zeroes(std.posix.termios);
    if (tcgetattr(fd, &value) != 0) return error.PtyGetSettingsFailed;
    return value;
}

fn isRaw(fd: c_int) !bool {
    var value: std.posix.termios = undefined;
    if (tcgetattr(fd, &value) != 0) return error.PtyGetSettingsFailed;
    return !value.lflag.ICANON and !value.lflag.ECHO;
}

const Src = struct {
    fd: c_int,

    pub fn receive(p: Src, buf: []u8) !?usize {
        while (true) {
            const bytes = read(p.fd, buf.ptr, buf.len);
            if (bytes > 0) return @intCast(bytes);
            if (bytes == 0) return null;
            switch (std.posix.errno(bytes)) {
                .INTR => continue,
                .AGAIN => return null,
                else => |err| return std.posix.unexpectedErrno(err),
            }
        }
    }
};

fn setNonblocking(fd: c_int) !c_int {
    const saved = fcntl(fd, get_flags);
    if (saved < 0 or fcntl(fd, set_flags, @as(c_int, saved | nonblocking)) == -1)
        return error.PtySetNonblockingFailed;
    return saved;
}

pub fn testAlreadyExited(ctx: *Case) !void {
    const version = try ctx.pi(&.{"--version"}, .{ .mock = false });
    const expected = std.mem.trimEnd(u8, version.stdout, "\r\n");
    try std.testing.expect(expected.len > 4);
    const pty = try Pty.open();
    defer pty.close(ctx.io);
    const before = try settings(pty.slave.handle);
    const original_flags = fcntl(pty.master.handle, get_flags);
    if (original_flags < 0) return error.PtyGetFlagsFailed;
    var child = try std.process.spawn(ctx.io, .{
        .argv = &.{ ctx.binary, "--version" },
        .cwd = .{ .path = ctx.root },
        .environ_map = &ctx.env,
        .stdin = .{ .file = pty.slave },
        .stdout = .{ .file = pty.slave },
        .stderr = .{ .file = pty.slave },
    });
    defer proc.cleanup(&child, ctx.io);
    // Wait for the exact, bounded fixture child BEFORE the first read. This
    // reproduces the macOS late redraw race, not just a fast interactive run.
    const deadline = proc.now(ctx.io, 5000);
    while (!proc.expired(ctx.io, deadline)) {
        if (try proc.reap(&child, ctx.io)) |term| {
            try std.testing.expect(term == .exited and term.exited == 0);
            break;
        }
        try Io.sleep(ctx.io, .fromMilliseconds(2), .awake);
    } else return error.PtyFixtureTimedOut;
    var data: std.ArrayList(u8) = .empty;
    {
        const saved = try setNonblocking(pty.master.handle);
        defer _ = fcntl(pty.master.handle, set_flags, saved);
        const src: Src = .{ .fd = pty.master.handle };
        var first: [1]u8 = undefined;
        try std.testing.expectEqual(@as(?usize, 1), try src.receive(&first));
        try std.testing.expectEqualStrings(expected[0..1], &first);
        try data.appendSlice(ctx.a, &first);
        try tail.drain(ctx, &data, src);
    }
    try std.testing.expectEqual(original_flags, fcntl(pty.master.handle, get_flags));
    try std.testing.expect(std.meta.eql(before, try settings(pty.slave.handle)));
    try std.testing.expectEqualStrings(expected, std.mem.trimEnd(u8, data.items, "\r\n"));
}

/// Real terminal stdin, real pipes for both output streams. Supplying no
/// keystrokes makes any accidental attempt to read from the terminal fail
/// against the driver's fixed timeout instead of silently passing on EOF.
pub fn testRedirectedOutput(ctx: *Case) !void {
    const t = std.testing;
    const pty = try Pty.open();
    defer pty.close(ctx.io);
    const initial = try settings(pty.slave.handle);
    try t.expect(try pty.slave.isTty(ctx.io));
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.answers(&.{"only the answer"});
    const common = &[_][]const u8{ ctx.binary, "--offline", "--mock-script", try ctx.path("answers.json"), "--no-session" };
    for ([_]struct { []const []const u8, bool }{
        .{ &.{"prompt"}, true },
        .{ &.{ "--mode", "text", "prompt" }, true },
        .{ &.{}, false },
    }) |case| {
        const result = try proc.collect(ctx.a, ctx.io, .{
            .argv = try std.mem.concat(ctx.a, []const u8, &.{ common, case[0] }),
            .cwd = ctx.root,
            .environ = &ctx.env,
            .stdin = .{ .file = pty.slave },
            .each_limit = 16 * 1024,
            .timeout_ms = 6000,
        });
        try t.expect(result.term == .exited);
        if (case[1]) {
            try t.expectEqual(@as(u8, 0), result.term.exited);
            try t.expectEqualStrings("only the answer\n", result.stdout);
        } else {
            try t.expect(result.term.exited != 0);
            try t.expectEqualStrings("", result.stdout);
            try Case.contains(result.stderr, "ExpectedPrompt");
        }
        try t.expect(std.meta.eql(initial, try settings(pty.slave.handle)));
    }
}

pub const Options = driving.Options;

pub fn run(ctx: *Case, options: Options) !struct { output: []const u8, term: Term } {
    const pty = try Pty.open();
    defer pty.close(ctx.io);
    const initial = try settings(pty.slave.handle);
    const saved = try setNonblocking(pty.master.handle);
    defer _ = fcntl(pty.master.handle, set_flags, saved);
    const args = try terminalArgs(ctx, options);
    var child = try std.process.spawn(ctx.io, .{
        .argv = args,
        .cwd = .{ .path = ctx.root },
        .environ_map = &ctx.env,
        .stdin = .{ .file = pty.slave },
        .stdout = .{ .file = pty.slave },
        .stderr = .{ .file = pty.slave },
    });
    defer proc.cleanup(&child, ctx.io);

    const reader: Src = .{ .fd = pty.master.handle };
    var output: std.ArrayList(u8) = .empty;
    var drive = try driving.Drive.init(ctx.io, options);
    const deadline = proc.now(ctx.io, options.timeout_ms);
    while (!proc.expired(ctx.io, deadline)) {
        if (try proc.reap(&child, ctx.io)) |term| {
            try tail.drain(ctx, &output, reader);
            if (!drive.complete()) return error.PtyExitedBeforeInput;
            if (!std.meta.eql(initial, try settings(pty.slave.handle))) return error.PtySettingsNotRestored;
            return .{ .output = output.items, .term = term };
        }
        var buf: [4096]u8 = undefined;
        const chunk = try reader.receive(&buf);
        if (chunk) |n| {
            if (n > output_cap - output.items.len) return error.PtyTailLimit;
            try output.appendSlice(ctx.a, buf[0..n]);
        }
        if (try drive.next(ctx.io, output.items, try isRaw(pty.slave.handle), false)) |keys| {
            if (drive.takeResize()) |next| {
                const dimensions: std.posix.winsize = .{ .row = next.rows, .col = next.columns, .xpixel = 0, .ypixel = 0 };
                if (ioctl(pty.slave.handle, set_winsize, &dimensions) != 0) return error.PtyResizeFailed;
            }
            const n = write(pty.master.handle, keys.ptr, keys.len);
            if (n > 0) {
                try drive.written(ctx.io, @intCast(n), output.items.len);
            } else switch (std.posix.errno(n)) {
                .INTR, .AGAIN, .SUCCESS => {},
                else => |err| return std.posix.unexpectedErrno(err),
            }
        }
        if (chunk == null) try Io.sleep(ctx.io, .fromMilliseconds(2), .awake);
    }
    var diag: [3072]u8 = undefined;
    std.debug.print("PTY timed out at stage {d}; capture tail {s}\n", .{
        drive.index, Case.escapeExcerpt(output.items[output.items.len -| 768..], &diag),
    });
    return error.PtyFixtureTimedOut;
}

fn terminalArgs(ctx: *const Case, options: Options) ![]const []const u8 {
    var args: std.ArrayList([]const u8) = .empty;
    try args.append(ctx.a, ctx.binary);
    if (options.fixture_url) |url| {
        if (!Case.localBase(url)) return error.NonLoopbackFixture;
        try args.appendSlice(ctx.a, &.{
            "--provider", "openai", "--base-url", url, "--api-key", "dummy",
            "--no-tools",
        });
        if (options.force_stream) try args.appendSlice(ctx.a, &.{ "--stream", "--request-timeout-ms", "6000" });
    } else try args.appendSlice(ctx.a, &.{ "--offline", "--mock-script", try ctx.path("answers.json") });
    try args.append(ctx.a, "-i");
    if (options.resume_mode) try args.append(ctx.a, "--resume") else if (options.no_session)
        try args.append(ctx.a, "--no-session")
    else
        try args.appendSlice(ctx.a, &.{ "--session", options.session });
    try args.appendSlice(ctx.a, &.{ "--tui-mode", "fullscreen" });
    try args.appendSlice(ctx.a, options.flags);
    return args.items;
}
