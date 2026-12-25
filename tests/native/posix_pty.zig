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
extern "c" fn setsid() std.posix.pid_t;
extern "c" fn fork() std.posix.pid_t;
extern "c" fn setpgid(pid: std.posix.pid_t, group: std.posix.pid_t) c_int;
extern "c" fn tcsetpgrp(fd: c_int, group: std.posix.pid_t) c_int;
extern "c" fn tcgetpgrp(fd: c_int) std.posix.pid_t;
extern "c" fn pipe(descriptors: *[2]c_int) c_int;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn execv(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn waitpid(pid: std.posix.pid_t, status: *u32, flags: c_int) std.posix.pid_t;
extern "c" fn _exit(code: c_int) noreturn;

// Linux UAPI TIOCSCTTY; Darwin XNU _IO('t', 97).
const claim_tty: c_ulong = if (linux) 0x540e else 0x20007461;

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

const Result = struct { output: []const u8, term: Term };

pub fn run(ctx: *Case, options: Options) !Result {
    return runMode(ctx, options, false, null);
}

pub fn runJobControl(ctx: *Case, options: Options) !Result {
    return runMode(ctx, options, true, null);
}

pub const IdleComposerFrame = struct {
    size: driving.Size,
    repaint: []const u8,
};

fn logicalFrameAtCaptureEnd(output: []const u8, frame: []const u8, onlcr: bool) bool {
    const bytes = frame.len + if (onlcr) std.mem.countScalar(u8, frame, '\n') else @as(usize, 0);
    if (output.len < bytes) return false;
    const suffix = output[output.len - bytes ..];
    var pos: usize = 0;
    for (frame) |byte| {
        if (byte == '\n' and onlcr) {
            if (suffix[pos] != '\r') return false;
            pos += 1;
        }
        if (suffix[pos] != byte) return false;
        pos += 1;
    }
    return true;
}

const IdleComposer = struct {
    initial_frame: []const u8,
    frames: []const IdleComposerFrame,
    at_stage: usize = 1,
    picker_frames: ?struct { open: []const u8, next_key: []const u8 } = null,
    index: usize = 0,
    capture_start: ?usize = null,

    fn complete(self: IdleComposer) bool {
        return self.index == self.frames.len;
    }

    fn viewport(slave: c_int) !std.posix.winsize {
        var measured = std.mem.zeroes(std.posix.winsize);
        if (ioctl(slave, std.posix.T.IOCGWINSZ, &measured) != 0) return error.PtyIdleResizeQueryFailed;
        return measured;
    }

    /// At the next input stage, apply real geometry but send no keys. Only
    /// exact bytes emitted after that geometry acknowledgement can advance
    /// this witness; a body found in the old capture cannot satisfy it.
    fn step(self: *IdleComposer, slave: c_int, output: []const u8, prior_cursor: usize, onlcr: bool) !bool {
        if (self.complete()) return true;
        const next = self.frames[self.index];
        if (self.capture_start == null) {
            if (self.index == 0) {
                if (self.picker_frames != null) {
                    if (!logicalFrameAtCaptureEnd(output[prior_cursor..], self.initial_frame, onlcr)) return false;
                } else if (!std.mem.endsWith(u8, output[prior_cursor..], self.initial_frame)) return false;
            }
            const old = try viewport(slave);
            if ((old.col == next.size.columns) == (old.row == next.size.rows))
                return error.PtyIdleResizeMustChangeOneAxis;
            const requested: std.posix.winsize = .{ .row = next.size.rows, .col = next.size.columns, .xpixel = 0, .ypixel = 0 };
            if (ioctl(slave, set_winsize, &requested) != 0) return error.PtyResizeFailed;
            const acknowledged = try viewport(slave);
            if (acknowledged.col != requested.col or acknowledged.row != requested.row) return error.PtyIdleResizeNotAcknowledged;
            self.capture_start = output.len;
            return false;
        }
        const fresh = output[self.capture_start.?..];
        var pos: usize = 0;
        for (next.repaint) |byte| {
            // Compare only the exact expected logical frame and the slave's
            // known ONLCR translation. Do not strip arbitrary controls.
            if (byte == '\n' and onlcr) {
                if (pos == fresh.len) return false;
                if (fresh[pos] != '\r') return error.PtyIdleRepaintDiffers;
                pos += 1;
            }
            if (pos == fresh.len) return false;
            if (fresh[pos] != byte) return error.PtyIdleRepaintDiffers;
            pos += 1;
        }
        if (pos != fresh.len) return error.PtyIdleRepaintDiffers;
        self.index += 1;
        self.capture_start = null;
        return self.complete();
    }
};

/// Separate driver for one small owned composer fixture. Existing keyboard
/// and Windows drivers continue to require a nonempty write for each stage.
pub fn runIdleComposer(ctx: *Case, options: Options, initial_frame: []const u8, frames: []const IdleComposerFrame) !Result {
    if (options.stages.len != 3 or options.keys.len != 0 or frames.len == 0 or
        frames.len > 3 or initial_frame.len == 0 or initial_frame.len > 1024)
        return error.InvalidIdleComposerFixture;
    // This fixture waits for the complete software-caret prompt, not the
    // legacy bare-prompt suffix. Its first key still requires actual raw mode.
    const startup = options.stages[0].wait_for;
    if (startup != .saw or startup.saw.len == 0 or startup.saw.len > 256) return error.InvalidIdleComposerFixture;
    for (options.stages) |stage| {
        if (stage.resize != null or stage.confirm_windows_resize or stage.release != null) return error.InvalidIdleComposerFixture;
    }
    for (frames) |frame| {
        if (frame.size.columns < 8 or frame.size.columns > 200 or frame.size.rows < 2 or
            frame.size.rows > 80 or frame.repaint.len == 0 or frame.repaint.len > 1024)
            return error.InvalidIdleComposerFixture;
    }
    var idle: IdleComposer = .{ .initial_frame = initial_frame, .frames = frames };
    return runMode(ctx, options, false, &idle);
}

/// The first send opens the modal and may briefly restore normal
/// termios. Only a full, raw modal frame admits the separate anchor key
/// stage; the actual idle resize witness is armed after that stage.
pub fn runIdleWrappedPicker(ctx: *Case, options: Options, open_frame: []const u8, anchor_frame: []const u8, frames: []const IdleComposerFrame, next_key_frame: []const u8) !Result {
    if (options.stages.len != 5 or options.keys.len != 0 or frames.len != 3 or
        open_frame.len == 0 or open_frame.len > 1024 or anchor_frame.len == 0 or anchor_frame.len > 1024 or
        next_key_frame.len == 0 or next_key_frame.len > 1024)
        return error.InvalidIdleWrappedPickerFixture;
    for (options.stages) |stage| {
        if (stage.wait_for != .saw or stage.wait_for.saw.len == 0 or stage.wait_for.saw.len > 256 or
            stage.resize != null or stage.confirm_windows_resize or stage.release != null)
            return error.InvalidIdleWrappedPickerFixture;
    }
    for (frames) |frame| {
        if (frame.size.columns < 8 or frame.size.columns > 200 or frame.size.rows < 2 or
            frame.size.rows > 80 or frame.repaint.len == 0 or frame.repaint.len > 1024)
            return error.InvalidIdleWrappedPickerFixture;
    }
    var idle: IdleComposer = .{
        .initial_frame = anchor_frame,
        .frames = frames,
        .at_stage = 2,
        .picker_frames = .{ .open = open_frame, .next_key = next_key_frame },
    };
    return runMode(ctx, options, false, &idle);
}

fn runMode(ctx: *Case, options: Options, job: bool, idle: ?*IdleComposer) !Result {
    if (options.mapped_thinking_fixture != null and (job or idle != null)) return error.InvalidMappedThinkingFixture;
    const tree_escape = options.owned_tree_escape;
    if (tree_escape and (job or idle != null or !driving.isOwnedTreeEscapeFixture(options)))
        return error.InvalidOwnedTreeEscapeFixture;
    const label_escape = options.owned_tree_label_escape;
    if (label_escape and (job or idle != null or !driving.isOwnedTreeLabelEscapeFixture(options)))
        return error.InvalidOwnedTreeEscapeFixture;
    const summary_keys = options.owned_tree_summary_keys;
    if (summary_keys and (job or idle != null or !driving.isOwnedTreeSummaryKeysFixture(options)))
        return error.InvalidOwnedTreeEscapeFixture;
    // XNU revokes the controlling tty when our session-leader supervisor
    // exits. The supervisor checks the exact saved settings while the tty is
    // still live, both at the real stop and after reaping Pi. Keep the outer
    // comparison for non-job fixtures and for Linux.
    const revokes_slave = job and builtin.os.tag == .macos;
    const pty = try Pty.open();
    defer pty.close(ctx.io);
    const initial = try settings(pty.slave.handle);
    const saved = try setNonblocking(pty.master.handle);
    defer _ = fcntl(pty.master.handle, set_flags, saved);
    const target = try terminalArgs(ctx, options);
    const args = if (job)
        try std.mem.concat(ctx.a, []const u8, &.{ &.{ ctx.runner, "--fixture-pty-job-owner" }, target })
    else
        target;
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
            if (!revokes_slave and !std.meta.eql(initial, try settings(pty.slave.handle))) return error.PtySettingsNotRestored;
            return .{ .output = output.items, .term = term };
        }
        var buf: [4096]u8 = undefined;
        const chunk = try reader.receive(&buf);
        if (chunk) |n| {
            if (n > output_cap - output.items.len) return error.PtyTailLimit;
            try output.appendSlice(ctx.a, buf[0..n]);
        }
        // Keep the next real input stage unstarted throughout the idle
        // geometry changes and the full fresh-frame receipts.
        if (idle) |witness| {
            if (witness.picker_frames) |frames| {
                const expected: ?[]const u8 = switch (drive.index) {
                    1 => frames.open,
                    3 => frames.next_key,
                    else => null,
                };
                if (expected) |frame| {
                    if (!drive.started and (!try isRaw(pty.slave.handle) or
                        !logicalFrameAtCaptureEnd(output.items[drive.cursor..], frame, initial.oflag.OPOST and initial.oflag.ONLCR)))
                    {
                        if (chunk == null) try Io.sleep(ctx.io, .fromMilliseconds(2), .awake);
                        continue;
                    }
                }
            }
            if (drive.index == witness.at_stage and !witness.complete()) {
                if (!try isRaw(pty.slave.handle)) return error.PtyIdleComposerNotRaw;
                if (!try witness.step(pty.slave.handle, output.items, drive.cursor, initial.oflag.OPOST and initial.oflag.ONLCR)) {
                    if (chunk == null) try Io.sleep(ctx.io, .fromMilliseconds(2), .awake);
                    continue;
                }
            }
        }
        // The raw witness is required only when opening a prompt stage.
        // On Darwin the owned job can finish and revoke the tty between
        // the reap poll above and a redundant query after the last write.
        const needs_raw = !drive.complete() and (options.stages.len == 0 or
            switch (options.stages[drive.index].wait_for) {
                .initial, .prompt => true,
                .saw => false,
            });
        const raw = if (!revokes_slave or needs_raw) try isRaw(pty.slave.handle) else false;
        if (idle != null and drive.index == 0 and !drive.started) {
            const startup = options.stages[0].wait_for.saw;
            const view = output.items[drive.cursor..];
            if (!raw or std.mem.indexOf(u8, view, "session entries") == null or !std.mem.endsWith(u8, view, startup)) {
                if (chunk == null) try Io.sleep(ctx.io, .fromMilliseconds(2), .awake);
                continue;
            }
        }
        const ready = drive.next(ctx.io, output.items, raw, false) catch |reason| {
            if (job and reason == error.PtyStepTimeout) {
                // Report only fixed markers from the owned fake session, not
                // terminal output, file paths, or literal command inputs.
                std.debug.print("Owned job PTY step {d}, raw={}, bytes={d}, opened={}, draft={}, resumed={}, refused={}, supervisor_error={}\n", .{
                    drive.index,
                    raw,
                    output.items.len,
                    std.mem.indexOf(u8, output.items, "session entries") != null,
                    std.mem.indexOf(u8, output.items, "prefix") != null,
                    std.mem.indexOf(u8, output.items, "Composer resumed.") != null,
                    std.mem.indexOf(u8, output.items, "Suspend needs a separate foreground job") != null,
                    std.mem.indexOf(u8, output.items, "CouldNotOwnSyntheticTty") != null or
                        std.mem.indexOf(u8, output.items, "JobFixtureForegroundFailed") != null or
                        std.mem.indexOf(u8, output.items, "OwnedComposerDidNotRestoreBeforeStop") != null,
                });
            }
            return reason;
        };
        if (ready) |keys| {
            if (drive.takeResize()) |next| {
                const dimensions: std.posix.winsize = .{ .row = next.rows, .col = next.columns, .xpixel = 0, .ypixel = 0 };
                if (ioctl(pty.slave.handle, set_winsize, &dimensions) != 0) return error.PtyResizeFailed;
            }
            const summary_split = if (summary_keys) driving.ownedTreeSummaryKeysSplit(options, drive.index) else null;
            const ascii_split = if (!job and idle == null) driving.treeAsciiSplit(options, drive.index) else null;
            if ((tree_escape and drive.index == 1) or (label_escape and drive.index == driving.owned_tree_label_split_stage) or summary_split != null or ascii_split != null) {
                const expected_keys: []const u8 = if (ascii_split) |split| split.keys else if (summary_split) |split| split.keys else if (label_escape) driving.owned_tree_label_split_keys else "\x1b[A";
                const forbidden_frame: []const u8 = if (ascii_split) |split| split.forbidden_frame else if (summary_split) |split| split.forbidden_frame else if (label_escape) driving.owned_tree_label_escape_focus else "[3/4] default Filter:";
                if (!std.mem.eql(u8, keys, expected_keys) or drive.offset != 0 or !raw)
                    return error.InvalidOwnedTreeEscapeFixture;
                const cursor = output.items.len;
                if (write(pty.master.handle, keys.ptr, 2) != 2)
                    return error.InvalidOwnedTreeEscapeFixture;
                const started = Io.Timestamp.now(ctx.io, .awake).toMilliseconds();
                const held = proc.now(ctx.io, 75);
                while (!proc.expired(ctx.io, held)) {
                    if (try reader.receive(&buf)) |n| {
                        if (n > output_cap - output.items.len) return error.PtyTailLimit;
                        try output.appendSlice(ctx.a, buf[0..n]);
                    }
                    if (!try isRaw(pty.slave.handle) or
                        std.mem.indexOf(u8, output.items[cursor..], "session entries") != null or
                        std.mem.indexOf(u8, output.items[cursor..], forbidden_frame) != null or
                        (label_escape and std.mem.indexOf(u8, output.items[cursor..], "Label saved.") != null) or
                        (summary_split != null and (std.mem.indexOf(u8, output.items[cursor..], "Select branch tip") != null or std.mem.indexOf(u8, output.items[cursor..], "Branch summary saved.") != null)) or
                        std.mem.indexOf(u8, output.items[cursor..], "Branch selected") != null)
                        return error.FixtureIncompleteTreeSequenceChangedView;
                    try Io.sleep(ctx.io, .fromMilliseconds(2), .awake);
                }
                if (proc.expired(ctx.io, drive.deadline) or proc.expired(ctx.io, deadline)) return error.PtyStepTimeout;
                const elapsed = Io.Timestamp.now(ctx.io, .awake).toMilliseconds() - started;
                const suffix_len = keys.len - 2;
                if (elapsed < 75 or write(pty.master.handle, keys[2..].ptr, suffix_len) != @as(isize, @intCast(suffix_len)))
                    return error.InvalidOwnedTreeEscapeFixture;
                if (ascii_split != null) {
                    std.debug.print("PTY owned tree ASCII CSI-u prefix held {d}ms before remainder\n", .{elapsed});
                } else if (summary_split != null) {
                    std.debug.print("PTY owned tree summary split CSI prefix held {d}ms before remainder\n", .{elapsed});
                } else if (label_escape) std.debug.print("PTY owned tree label split CSI prefix held {d}ms before remainder\n", .{elapsed}) else std.debug.print("PTY tree split CSI prefix held {d}ms before remainder\n", .{elapsed});
                try drive.written(ctx.io, keys.len, output.items.len);
                continue;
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

/// The supervisor and the Pi process share this newly allocated PTY, but
/// belong to different groups in one session. Only the exact child may
/// receive a continue or abort. Never touch the caller's terminal.
pub fn ownedJobSupervisor(a: std.mem.Allocator, io: Io, args: anytype) !void {
    if (args.len < 3 or !std.fs.path.isAbsolute(args[0]) or !Case.eql(args[1], "--offline") or
        !Case.eql(args[2], "--mock-script")) return error.UnownedJobFixture;
    const fd: c_int = 0;
    if (!try Io.File.stdin().isTty(io)) return error.UnownedJobFixture;
    const owner = setsid();
    if (owner <= 0 or ioctl(fd, claim_tty, @as(c_int, 0)) != 0 or tcgetpgrp(fd) != owner)
        return error.CouldNotOwnSyntheticTty;
    const initial = try settings(fd);
    const argv = try a.allocSentinel(?[*:0]const u8, args.len, null);
    for (args, argv) |item, *out| out.* = (try a.dupeZ(u8, item)).ptr;

    var gate: [2]c_int = undefined;
    if (pipe(&gate) != 0) return error.PtyGateFailed;
    var read_open = true;
    var write_open = true;
    defer if (read_open) {
        _ = close(gate[0]);
    };
    defer if (write_open) {
        _ = close(gate[1]);
    };
    const pid = fork();
    if (pid < 0) return error.JobFixtureForkFailed;
    if (pid == 0) {
        // Only async-signal-safe libc calls between fork and exec.
        _ = close(gate[1]);
        if (setpgid(0, 0) != 0) _exit(120);
        var permit: [1]u8 = undefined;
        if (read(gate[0], &permit, 1) != 1 or permit[0] != 'Y') _exit(121);
        _ = close(gate[0]);
        _ = execv(argv[0].?, argv.ptr);
        _exit(122);
    }
    var owns_child = true;
    defer if (owns_child) {
        // The pid cannot be reused while our own child is unreaped.
        std.posix.kill(pid, .KILL) catch {};
        var status: u32 = undefined;
        while (waitpid(pid, &status, 0) < 0 and std.posix.errno(@as(isize, -1)) == .INTR) {}
    };
    _ = close(gate[0]);
    read_open = false;
    if (setpgid(pid, pid) != 0 or tcsetpgrp(fd, pid) != 0 or tcgetpgrp(fd) != pid)
        return error.JobFixtureForegroundFailed;
    if (write(gate[1], "Y", 1) != 1) return error.PtyGateFailed;
    _ = close(gate[1]);
    write_open = false;

    const deadline = proc.now(io, 12000);
    var stopped = false;
    const W = std.posix.W;
    while (!proc.expired(io, deadline)) {
        var value: u32 = undefined;
        const result = waitpid(pid, &value, W.NOHANG | W.UNTRACED);
        if (result < 0) {
            const err = std.posix.errno(result);
            if (err == .INTR) continue;
            if (err == .CHILD) owns_child = false;
            return error.JobFixtureWaitFailed;
        }
        if (result == pid) {
            if (W.IFSTOPPED(value)) {
                if (stopped or W.STOPSIG(value) != .TSTP or !std.meta.eql(initial, try settings(fd)))
                    return error.OwnedComposerDidNotRestoreBeforeStop;
                stopped = true;
                try std.posix.kill(pid, .CONT);
            } else {
                owns_child = false;
                if (!stopped or !W.IFEXITED(value) or W.EXITSTATUS(value) != 0)
                    return error.JobFixtureDidNotStopAndExit;
                if (!std.meta.eql(initial, try settings(fd))) return error.PtySettingsNotRestored;
                return;
            }
        }
        try Io.sleep(io, .fromMilliseconds(2), .awake);
    }
    return error.JobFixtureTimedOut;
}

fn terminalArgs(ctx: *const Case, options: Options) ![]const []const u8 {
    var args: std.ArrayList([]const u8) = .empty;
    try args.append(ctx.a, ctx.binary);
    if (try driving.mappedThinkingArgs(ctx, options)) |mapped| {
        try args.appendSlice(ctx.a, mapped);
    } else if (options.fixture_url) |url| {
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
