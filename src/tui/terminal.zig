//! Temporary, foreground-only keyboard mode for the interactive editor.
//! No code-page, terminal profile or signal-handler changes. Restore the
//! original input before tools and local commands. During a provider wait,
//! an attached foreground monitor accepts a leading cancellation key only.
const std = @import("std");
const Io = std.Io;
const InterruptBindings = @import("keys.zig").InterruptBindings;
const os = @import("builtin").os.tag;
const supported_posix = switch (os) {
    .linux, .macos, .freebsd, .openbsd, .netbsd => true,
    else => false,
};

pub const Keyboard = if (os == .windows) Windows else if (supported_posix) Posix else Unsupported;
pub const Viewport = struct { columns: usize, rows: usize };

/// Job control is only safe when the composer owns a separate foreground
/// group. A redirected descriptor, an ordinary PTY fixture without a
/// controlling terminal, and a shared pipeline group are never stopped.
fn ownedForegroundPid() ?i32 {
    if (comptime supported_posix) {
        const pid = std.posix.system.getpid();
        if (pid <= 0) return null;
        const owns_group = if (comptime os == .linux and !@import("builtin").link_libc)
            std.os.linux.getpgid(pid) == @as(usize, @intCast(pid))
        else
            Posix.getpgrp() == pid;
        if (!owns_group) return null;

        // An absent, redirected or uncontrolling descriptor is a normal
        // refusal, including BADF. Read the kernel result without assuming
        // the descriptor is a live terminal.
        const fd = Io.File.stdin().handle;
        const foreground = if (comptime os == .linux and !@import("builtin").link_libc) linux_group: {
            var native_group: std.posix.pid_t = 0;
            const result = std.os.linux.tcgetpgrp(fd, &native_group);
            if (std.posix.errno(result) != .SUCCESS) return null;
            break :linux_group native_group;
        } else Posix.tcgetpgrp(fd);
        return if (foreground == pid) pid else null;
    }
    return null;
}

pub fn canSuspendComposer() bool {
    return ownedForegroundPid() != null;
}

pub fn suspendComposer() bool {
    if (comptime supported_posix) {
        const pid = ownedForegroundPid() orelse return false;
        // Address only this verified foreground process, never a group.
        // Zig uses native Linux syscalls for this target without libc.
        std.posix.kill(pid, .TSTP) catch return false;
        return true;
    }
    return false;
}

fn consumeInterrupt(reader: *Io.Reader, bindings: InterruptBindings) bool {
    const length = bindings.prefix(reader.buffered()) orelse return false;
    reader.toss(length);
    return true;
}

pub fn escapeTimeout(raw: ?[]const u8) ?u16 {
    const text = raw orelse return null;
    if (text.len == 0 or text.len > 3) return null;
    for (text) |b| if (b < '0' or b > '9') return null;
    const ms = std.fmt.parseInt(u16, text, 10) catch return null;
    return if (ms >= 1 and ms <= 500) ms else null;
}

/// Used only while the editor owns its foreground raw console. Peek at
/// readiness, leaving every input record in place for the original reader.
pub fn waitEscapeByte(reader: *Io.Reader, io: Io, ms: u16) !bool {
    if (reader.bufferedLen() != 0) return true;
    return Keyboard.escapeReady(io, ms);
}

pub const OwnedEscapeReadiness = enum { readable, expired, closed_or_unavailable };
pub const PosixEscapeReadiness = OwnedEscapeReadiness;

/// Only for the already-owned composer using its explicitly enabled wait.
/// Keep the same bounded poll and never take an input byte here.
pub fn waitPosixEscapeByte(reader: *Io.Reader, io: Io, ms: u16) !PosixEscapeReadiness {
    if (reader.bufferedLen() != 0) return .readable;
    if (comptime supported_posix) return Posix.escapeReadiness(io, ms);
    return .closed_or_unavailable;
}

/// Only the ordinary owned fork or tree picker may use the conservative
/// Windows probe. Never consume an event or reinterpret an inconclusive snapshot as
/// an elapsed standalone Escape. The earlier POSIX route is unchanged.
pub fn waitOwnedForkEscapeByte(reader: *Io.Reader, io: Io, ms: u16) !OwnedEscapeReadiness {
    if (comptime os == .windows) {
        if (reader.bufferedLen() != 0) return .readable;
        if (reader.vtable.stream != &Windows.consoleStream) return .closed_or_unavailable;
        // A full wide read can split a translated console burst. Its
        // continuation need not appear as another input record yet.
        if (reader.end >= Windows.console_read_units) return .closed_or_unavailable;
        return Windows.forkEscapeReadiness(io, ms);
    }
    return waitPosixEscapeByte(reader, io, ms);
}

/// Read the editor's own terminal dimensions; never switch mode, install
/// a resize handler, send a query escape, or read another input event.
pub fn viewport(io: Io) ?Viewport {
    return Keyboard.viewport(io);
}

pub const idle_composer_resize = os == .linux or os == .macos;
pub const windows_idle_composer = os == .windows and !@import("builtin").single_threaded;
pub const WindowsComposerRead = if (windows_idle_composer) Windows.ComposerRead else struct {};

pub const ComposerWait = union(enum) {
    input,
    use_original_read,
    idle,
    resized: Viewport,
};

/// The direct fullscreen composer retains the ordinary same-size idle result.
pub fn waitOwnedComposer(reader: *Io.Reader, io: Io, previous: Viewport) ComposerWait {
    return waitOwnedViewport(reader, io, previous);
}

/// The admitted raw picker samples without discarding same-size observations.
/// Here .idle means geometry is unavailable; .resized carries any known size.
pub fn waitOwnedPickerViewport(reader: *Io.Reader, io: Io) ComposerWait {
    return waitOwnedViewport(reader, io, null);
}

/// Neither the bounded poll nor the geometry query consumes input or installs
/// a signal handler. Call only between complete units in an owned raw view.
fn waitOwnedViewport(reader: *Io.Reader, io: Io, previous: ?Viewport) ComposerWait {
    if (comptime !idle_composer_resize) return .use_original_read;
    if (reader.bufferedLen() != 0) return .input;
    var descriptors = [_]std.posix.pollfd{.{ .fd = Io.File.stdin().handle, .events = std.posix.POLL.IN, .revents = 0 }};
    const count = std.posix.poll(&descriptors, 40) catch return .use_original_read;
    if (count != 0) {
        if (descriptors[0].revents & std.posix.POLL.IN != 0) return .input;
        // Let the existing reader handle hangup/error and any final input.
        return .use_original_read;
    }
    const observed = viewport(io) orelse return .idle;
    if (previous) |known| if (observed.columns == known.columns and observed.rows == known.rows) return .idle;
    return .{ .resized = observed };
}

/// Standard file I/O on Windows console handles uses the system code page.
/// Use UTF-16 only for real console handles, never for a redirected pipe and
/// never by changing the shared input or output code page.
pub fn consoleReader(buffer: *[4096]u8) ?Io.Reader {
    if (os != .windows) return null;
    var mode: u32 = 0;
    if (Windows.GetConsoleMode(Io.File.stdin().handle, &mode) == 0) return null;
    return .{ .vtable = &.{ .stream = Windows.consoleStream }, .buffer = buffer, .seek = 0, .end = 0 };
}

pub fn consoleOutput() bool {
    if (os != .windows) return false;
    var mode: u32 = 0;
    return Windows.GetConsoleMode(Io.File.stdout().handle, &mode) != 0;
}

pub fn writeConsole(bytes: []const u8) !void {
    if (os != .windows) unreachable;
    return writeConsoleWithHandle(bytes, null);
}

fn writeConsoleWithHandle(bytes: []const u8, owned: ?Windows.Handle) !void {
    var units: [1024]u16 = undefined;
    var rest = bytes;
    while (rest.len != 0) {
        var n = @min(rest.len, units.len);
        while (n != 0 and n < rest.len and (rest[n] & 0xc0) == 0x80) n -= 1;
        if (n == 0) return error.InvalidUtf8;
        const count = try std.unicode.utf8ToUtf16Le(&units, rest[0..n]);
        var offset: usize = 0;
        while (offset < count) {
            var written: u32 = 0;
            if (Windows.WriteConsoleW(owned orelse Io.File.stdout().handle, units[offset..].ptr, @intCast(count - offset), &written, null) == 0 or written == 0 or written > count - offset) return error.WriteFailed;
            offset += written;
        }
        rest = rest[n..];
    }
}

// Darwin's public ioctl declaration takes unsigned long, not the common
// libc wrapper's c_int. Pass the actual winsize pointer through its C varargs.
// See XNU bsd/sys/ioctl.h and bsd/sys/ttycom.h.
const Darwin = struct {
    extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;

    fn dimensions(fd: c_int, size: *std.posix.winsize) bool {
        while (true) switch (std.posix.errno(ioctl(fd, std.posix.T.IOCGWINSZ, size))) {
            .SUCCESS => return true,
            .INTR => continue,
            else => return false,
        };
    }
};

const Posix = struct {
    extern "c" fn getpgrp() std.c.pid_t;
    // Darwin/BSD expose the POSIX result directly, not a Linux out pointer.
    extern "c" fn tcgetpgrp(fd: c_int) std.c.pid_t;

    saved: std.posix.termios,
    columns: usize,
    rows: usize,

    pub fn enter(io: Io) ?Posix {
        const handle = Io.File.stdin().handle;
        const saved = std.posix.tcgetattr(handle) catch return null;
        // Avoid taking over a tty already owned by a raw-mode application.
        if (!saved.lflag.ICANON or !saved.lflag.ECHO) return null;
        var next = saved;
        next.lflag.ICANON = false;
        next.lflag.ECHO = false;
        next.lflag.ECHONL = false;
        next.lflag.IEXTEN = false;
        next.lflag.ISIG = false;
        next.iflag.ICRNL = false;
        next.iflag.IXON = false;
        next.cc[@intFromEnum(std.posix.V.MIN)] = 1;
        next.cc[@intFromEnum(std.posix.V.TIME)] = 0;

        var size = std.mem.zeroes(std.posix.winsize);
        // Query the actual editor tty. Keep the compact layout on failure
        // instead of reading an undefined ioctl result or assuming 24 rows.
        if (os == .macos) {
            if (!Darwin.dimensions(handle, &size)) size = std.mem.zeroes(std.posix.winsize);
        } else {
            const result = io.operate(.{ .device_io_control = .{
                .file = .stdin(),
                .code = std.posix.T.IOCGWINSZ,
                .arg = &size,
            } }) catch return null;
            if (result.device_io_control < 0) size = std.mem.zeroes(std.posix.winsize);
        }
        std.posix.tcsetattr(handle, .NOW, next) catch return null;
        return .{ .saved = saved, .columns = if (size.col > 0) size.col else 80, .rows = @max(1, size.row) };
    }

    fn viewport(io: Io) ?Viewport {
        var size = std.mem.zeroes(std.posix.winsize);
        if (os == .macos) {
            if (!Darwin.dimensions(Io.File.stdin().handle, &size)) return null;
        } else {
            const query = io.operate(.{ .device_io_control = .{
                .file = .stdin(),
                .code = std.posix.T.IOCGWINSZ,
                .arg = &size,
            } }) catch return null;
            if (query.device_io_control < 0) return null;
        }
        if (size.col == 0 or size.row == 0) return null;
        return .{ .columns = size.col, .rows = size.row };
    }

    fn escapeReady(io: Io, ms: u16) !bool {
        return (try escapeReadiness(io, ms)) == .readable;
    }

    fn escapeReadiness(_: Io, ms: u16) !PosixEscapeReadiness {
        var descriptors = [_]std.posix.pollfd{.{ .fd = Io.File.stdin().handle, .events = std.posix.POLL.IN, .revents = 0 }};
        const count = try std.posix.poll(&descriptors, @intCast(ms));
        return classifyEscapeReadiness(count != 0, descriptors[0]);
    }

    fn classifyEscapeReadiness(signalled: bool, descriptor: std.posix.pollfd) PosixEscapeReadiness {
        if (!signalled) return .expired;
        if (descriptor.revents & std.posix.POLL.IN != 0) return .readable;
        return .closed_or_unavailable;
    }

    fn interrupt(reader: *Io.Reader, bindings: InterruptBindings) !bool {
        var descriptors = [_]std.posix.pollfd{.{ .fd = Io.File.stdin().handle, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&descriptors, 0) == 0) return false;
        if (descriptors[0].revents & std.posix.POLL.IN == 0) return error.EndOfStream;
        _ = try reader.peekByte();
        return consumeInterrupt(reader, bindings);
    }

    pub fn restore(self: Posix) !void {
        try std.posix.tcsetattr(Io.File.stdin().handle, .NOW, self.saved);
    }
};

const Windows = struct {
    const Handle = std.os.windows.HANDLE;
    const Coord = extern struct { x: i16, y: i16 };
    const Rect = extern struct { left: i16, top: i16, right: i16, bottom: i16 };
    const Info = extern struct { size: Coord, cursor: Coord, attributes: u16, window: Rect, max: Coord };
    extern "kernel32" fn ReadConsoleW(handle: Handle, data: [*]u16, count: u32, read: *u32, control: ?*anyopaque) callconv(.winapi) i32;
    extern "kernel32" fn WriteConsoleW(handle: Handle, data: [*]const u16, count: u32, written: *u32, reserved: ?*anyopaque) callconv(.winapi) i32;
    extern "kernel32" fn GetConsoleMode(handle: Handle, mode: *u32) callconv(.winapi) i32;
    extern "kernel32" fn SetConsoleMode(handle: Handle, mode: u32) callconv(.winapi) i32;
    extern "kernel32" fn GetConsoleScreenBufferInfo(handle: Handle, info: *Info) callconv(.winapi) i32;

    saved: u32,
    columns: usize,
    rows: usize,

    // The line reader and editor consume bytes one scalar at a time. Retain
    // the rest of a console burst across consecutive interactive prompts.
    const console_read_units = 1024;

    fn consoleStream(reader: *Io.Reader, _: *Io.Writer, _: Io.Limit) Io.Reader.StreamError!usize {
        if (reader.bufferedLen() != 0 or reader.buffer.len < 4096) return error.ReadFailed;
        var chars: [console_read_units + 1]u16 = undefined;
        var n: u32 = 0;
        const handle = Io.File.stdin().handle;
        if (ReadConsoleW(handle, &chars, chars.len - 1, &n, null) == 0) return error.ReadFailed;
        if (n == 0) return error.EndOfStream;
        if (chars[n - 1] >= 0xd800 and chars[n - 1] <= 0xdbff) {
            var extra: u32 = 0;
            if (ReadConsoleW(handle, chars[n..].ptr, 1, &extra, null) == 0 or extra != 1) return error.ReadFailed;
            n += 1;
        }
        reader.seek = 0;
        reader.end = std.unicode.utf16LeToUtf8(reader.buffer, chars[0..n]) catch return error.ReadFailed;
        return 0;
    }

    pub fn enter(_: Io) ?Windows {
        const stdin = Io.File.stdin().handle;
        const stdout = Io.File.stdout().handle;
        var input: u32 = 0;
        var output: u32 = 0;
        if (GetConsoleMode(stdin, &input) == 0 or GetConsoleMode(stdout, &output) == 0) return null;
        const processed = 0x01;
        const line = 0x02;
        const echo = 0x04;
        const vt_input = 0x0200;
        const vt_output = 0x04;
        if (output & vt_output == 0 or input & (echo | line) != (echo | line)) return null;
        var info: Info = undefined;
        if (GetConsoleScreenBufferInfo(stdout, &info) == 0) return null;
        const width = @as(i32, info.window.right) - info.window.left + 1;
        const height = @as(i32, info.window.bottom) - info.window.top + 1;
        if (width <= 0 or height <= 0) return null;
        const next = (input & ~@as(u32, processed | line | echo)) | vt_input;
        if (SetConsoleMode(stdin, next) == 0) return null;
        return .{ .saved = input, .columns = @intCast(width), .rows = @intCast(height) };
    }

    fn viewport(_: Io) ?Viewport {
        return viewportAt(Io.File.stdout().handle);
    }

    fn viewportAt(output: Handle) ?Viewport {
        var info: Info = undefined;
        if (GetConsoleScreenBufferInfo(output, &info) == 0) return null;
        const width = @as(i32, info.window.right) - info.window.left + 1;
        const height = @as(i32, info.window.bottom) - info.window.top + 1;
        if (width <= 0 or height <= 0) return null;
        return .{ .columns = @intCast(width), .rows = @intCast(height) };
    }

    /// One helper per editor, not per key. It calls only the existing wide
    /// reader's buffer fill. The foreground owns rendering, key decoding
    /// and all console mode changes. A requested read always ends naturally:
    /// neither a repaint failure nor a stop hint cancels the console read.
    const ComposerRead = struct {
        const Phase = enum(u32) { idle, reading, finished, stopping };
        const interval_ms: u32 = 40;

        thread: ?std.Thread = null,
        request_event: ?Handle = null,
        finish_event: ?Handle = null,
        reader: ?*Io.Reader = null,
        output: ?Handle = null,
        state: std.atomic.Value(u32) = .init(@intFromEnum(Phase.idle)),
        read_error: ?Io.Reader.Error = null,
        unavailable: bool = false,

        extern "kernel32" fn CreateEventW(attributes: ?*anyopaque, manual: i32, initial: i32, name: ?[*:0]const u16) callconv(.winapi) ?Handle;
        extern "kernel32" fn SetEvent(event: Handle) callconv(.winapi) i32;
        extern "kernel32" fn WaitForSingleObject(handle: Handle, ms: u32) callconv(.winapi) u32;
        extern "kernel32" fn CloseHandle(handle: Handle) callconv(.winapi) i32;
        extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;

        fn phase(self: *const ComposerRead) Phase {
            return @enumFromInt(self.state.load(.acquire));
        }

        fn publish(self: *ComposerRead, next: Phase) void {
            self.state.store(@intFromEnum(next), .release);
        }

        fn waitHint(event: Handle) void {
            const result = WaitForSingleObject(event, interval_ms);
            // Events shorten the wait only. No wait result grants ownership;
            // retry the atomic phase even on a missed/failed notification.
            if (result != 0 and result != 0x102) Sleep(interval_ms);
        }

        fn run(self: *ComposerRead) void {
            while (true) switch (self.phase()) {
                .idle, .finished => waitHint(self.request_event.?),
                .stopping => return,
                .reading => {
                    self.read_error = if (self.reader.?.peekByte()) |_| null else |err| err;
                    // Exactly one producer until the foreground releases this
                    // generation. On success the full burst is still buffered.
                    self.publish(.finished);
                    _ = SetEvent(self.finish_event.?);
                },
            };
        }

        fn open(self: *ComposerRead, reader: *Io.Reader) bool {
            const output = Io.File.stdout().handle;
            if (usableOutput(output) == null) return false;
            const request = CreateEventW(null, 0, 0, null) orelse return false;
            const finish_event = CreateEventW(null, 0, 0, null) orelse {
                _ = CloseHandle(request);
                return false;
            };
            self.reader = reader;
            self.output = output;
            self.request_event = request;
            self.finish_event = finish_event;
            self.thread = std.Thread.spawn(.{}, run, .{self}) catch {
                _ = CloseHandle(finish_event);
                _ = CloseHandle(request);
                self.* = .{};
                return false;
            };
            return true;
        }

        pub fn begin(self: *ComposerRead, reader: *Io.Reader) bool {
            std.debug.assert(self.phase() == .idle);
            if (reader.vtable.stream != &Windows.consoleStream or reader.bufferedLen() != 0) return false;
            if (self.thread == null) {
                if (self.unavailable) return false;
                if (!self.open(reader)) {
                    self.unavailable = true;
                    return false;
                }
            }
            if (self.reader.? != reader or self.output.? != Io.File.stdout().handle) return false;
            self.publish(.reading);
            _ = SetEvent(self.request_event.?);
            return true;
        }

        pub fn pending(self: *const ComposerRead) bool {
            return self.phase() == .reading;
        }

        pub fn wait(self: *const ComposerRead) void {
            waitHint(self.finish_event.?);
        }

        /// Acquire the completed generation before the foreground accesses the
        /// reader again. Do not toss or copy any part of that buffered burst.
        pub fn finish(self: *ComposerRead) Io.Reader.Error!void {
            while (self.pending()) self.wait();
            std.debug.assert(self.phase() == .finished);
            const read_error = self.read_error;
            self.publish(.idle);
            if (read_error) |err| return err;
        }

        fn usableOutput(output: Handle) ?Viewport {
            if (output != Io.File.stdout().handle) return null;
            var mode: u32 = 0;
            if (Windows.GetConsoleMode(output, &mode) == 0 or mode & 0x04 == 0) return null;
            return Windows.viewportAt(output);
        }

        pub fn viewport(self: *const ComposerRead) ?Viewport {
            if (!self.pending()) return null;
            return usableOutput(self.output.?);
        }

        /// The repaint is scoped to the original console handle. It cannot
        /// reroute bytes to an output pipe if that handle ceases to qualify.
        pub fn present(self: *const ComposerRead, expected: Viewport, bytes: []const u8) !bool {
            const measured = self.viewport() orelse return false;
            if (measured.columns != expected.columns or measured.rows != expected.rows or !self.pending()) return false;
            try writeConsoleWithHandle(bytes, self.output);
            return true;
        }

        pub fn close(self: *ComposerRead) void {
            const thread = self.thread orelse return;
            while (self.pending()) self.wait();
            self.publish(.stopping);
            _ = SetEvent(self.request_event.?);
            thread.join();
            _ = CloseHandle(self.finish_event.?);
            _ = CloseHandle(self.request_event.?);
            self.* = .{};
        }
    };

    const ConsoleEvent = extern struct {
        kind: u16,
        key: extern struct { down: i32, repeat: u16, vkey: u16, scan: u16, unit: u16, flags: u32 },
    };
    extern "kernel32" fn PeekConsoleInputW(handle: Handle, events: [*]ConsoleEvent, capacity: u32, count: *u32) callconv(.winapi) i32;
    extern "kernel32" fn ReadConsoleInputW(handle: Handle, events: [*]ConsoleEvent, capacity: u32, count: *u32) callconv(.winapi) i32;

    fn escapeReady(io: Io, ms: u16) !bool {
        comptime std.debug.assert(@sizeOf(ConsoleEvent) == 20 and @offsetOf(ConsoleEvent, "key") == 4);
        const duration: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } };
        const end = duration.toDeadline(io);
        const handle = Io.File.stdin().handle;
        while (true) {
            var events: [32]ConsoleEvent = undefined;
            var count: u32 = 0;
            if (PeekConsoleInputW(handle, &events, events.len, &count) == 0) return error.ReadFailed;
            for (events[0..count]) |event| {
                if (event.kind != 1 or event.key.down == 0) continue;
                if (event.key.unit != 0) return true;
                // Only VT-producing non-text keys can unblock ReadConsoleW.
                const key = event.key.vkey;
                if ((key >= 0x21 and key <= 0x28) or key == 0x2d or key == 0x2e or
                    (key >= 0x70 and key <= 0x87)) return true;
            }
            if (end.deadline.durationFromNow(io).raw.toNanoseconds() <= 0) return false;
            const tick: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(2), .clock = .awake } };
            try tick.sleep(io);
        }
    }

    const ForkEscapeSnapshot = enum { readable, no_input, inconclusive };

    // An incomplete peek may hide a producing event, and an unfamiliar
    // key-down is not proof of no input. Known modifier presses, releases
    // and non-key records do not feed the wide reader.
    fn classifyForkEscapeSnapshot(events: []const ConsoleEvent, complete: bool) ForkEscapeSnapshot {
        var inconclusive = !complete;
        for (events) |event| {
            switch (event.kind) {
                1 => {
                    const key = event.key.vkey;
                    if (event.key.down == 0) {
                        // Alt+numpad may emit a character on Alt release.
                        if (event.key.unit != 0 and (key == 0x12 or key == 0xa4 or key == 0xa5)) inconclusive = true;
                        continue;
                    }
                    if (event.key.unit != 0) return .readable;
                    if ((key >= 0x21 and key <= 0x28) or key == 0x2d or key == 0x2e or
                        (key >= 0x70 and key <= 0x87)) return .readable;
                    if ((key >= 0x10 and key <= 0x12) or (key >= 0xa0 and key <= 0xa5)) continue;
                    inconclusive = true;
                },
                2, 4, 8, 16 => {},
                else => inconclusive = true,
            }
        }
        return if (inconclusive) .inconclusive else .no_input;
    }

    fn forkEscapeReadiness(io: Io, ms: u16) !OwnedEscapeReadiness {
        comptime std.debug.assert(@sizeOf(ConsoleEvent) == 20 and @offsetOf(ConsoleEvent, "key") == 4);
        const handle = Io.File.stdin().handle;
        const duration: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } };
        const end = duration.toDeadline(io);
        while (true) {
            var mode: u32 = 0;
            if (GetConsoleMode(handle, &mode) == 0 or mode & 7 != 0 or mode & 0x0200 == 0)
                return .closed_or_unavailable;
            var events: [32]ConsoleEvent = undefined;
            var count: u32 = 0;
            if (PeekConsoleInputW(handle, &events, events.len, &count) == 0 or count > events.len)
                return .closed_or_unavailable;
            switch (classifyForkEscapeSnapshot(events[0..count], count < events.len)) {
                .readable => return .readable,
                .inconclusive => return .closed_or_unavailable,
                .no_input => {},
            }
            if (end.deadline.durationFromNow(io).raw.toNanoseconds() <= 0) return .expired;
            const tick: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(2), .clock = .awake } };
            try tick.sleep(io);
        }
    }

    fn isInput(event: ConsoleEvent) bool {
        if (event.kind != 1 or event.key.down == 0) return false;
        return event.key.vkey < 0x10 or event.key.vkey > 0x12 or event.key.unit != 0;
    }

    fn interrupt(_: *Io.Reader, bindings: InterruptBindings) !bool {
        comptime std.debug.assert(@sizeOf(ConsoleEvent) == 20 and @offsetOf(ConsoleEvent, "key") == 4);
        const handle = Io.File.stdin().handle;
        var events: [32]ConsoleEvent = undefined;
        var count: u32 = 0;
        if (PeekConsoleInputW(handle, &events, events.len, &count) == 0) return error.ReadFailed;
        const pending = events[0..count];
        for (pending, 0..) |event, i| {
            // Leave the first ordinary key or any incomplete escape in place.
            if (!isInput(event)) continue;
            const key = event.key;
            const fixed = key.unit == 3 or (key.vkey == 0x43 and key.flags & 0x0c != 0);
            const function = key.unit == 0 and key.vkey >= 0x71 and key.vkey <= 0x7b and
                key.flags & 0x1f == 0 and bindings.accepts(@intCast(key.vkey - 0x6f));
            var consumed: usize = if (fixed or function) i + 1 else 0;
            if (consumed == 0 and key.unit == 27) {
                // A console host may present a VT sequence as character events.
                // Inspect a complete short prefix without altering the queue.
                var bytes: [InterruptBindings.max_sequence_bytes]u8 = undefined;
                var n: usize = 0;
                for (pending[i..], i..) |candidate, j| {
                    if (!isInput(candidate)) continue;
                    if (candidate.key.unit == 0 or candidate.key.unit > 127 or n == bytes.len) break;
                    bytes[n] = @intCast(candidate.key.unit);
                    n += 1;
                    if (bindings.prefix(bytes[0..n]) != null) {
                        consumed = j + 1;
                        break;
                    }
                }
            }
            if (consumed == 0) return false;
            var read: u32 = 0;
            if (ReadConsoleInputW(handle, &events, @intCast(consumed), &read) == 0 or read != consumed) return error.ReadFailed;
            return true;
        }
        return false;
    }

    pub fn restore(self: Windows) !void {
        if (SetConsoleMode(Io.File.stdin().handle, self.saved) == 0) return error.TerminalRestoreFailed;
    }
};

const Unsupported = struct {
    columns: usize = 80,
    rows: usize = 1,
    pub fn enter(_: Io) ?Unsupported {
        return null;
    }
    fn escapeReady(_: Io, _: u16) !bool {
        return false;
    }
    fn interrupt(_: *Io.Reader, _: InterruptBindings) !bool {
        return false;
    }
    fn viewport(_: Io) ?Viewport {
        return null;
    }
    pub fn restore(_: Unsupported) !void {}
};

test "Escape timeout recognizes only explicit bounded milliseconds and never flushes buffered input" {
    const t = std.testing;
    try t.expect(escapeTimeout(null) == null);
    try t.expect(escapeTimeout("0") == null);
    try t.expect(escapeTimeout("501") == null);
    try t.expect(escapeTimeout(" 20") == null);
    try t.expect(escapeTimeout("10ms") == null);
    try t.expectEqual(@as(?u16, 10), escapeTimeout("10"));
    try t.expectEqual(@as(?u16, 500), escapeTimeout("500"));

    var data = Io.Reader.fixed("b");
    try t.expect(try waitEscapeByte(&data, t.io, 10));
    try t.expectEqual(@as(u8, 'b'), try data.takeByte());
}

test "owned POSIX escape readiness distinguishes elapsed polls, closure and bytes to drain" {
    if (comptime !supported_posix) return error.SkipZigTest;
    const t = std.testing;
    const poll = std.posix.POLL;
    var descriptor: std.posix.pollfd = .{ .fd = 0, .events = poll.IN, .revents = 0 };
    try t.expectEqual(PosixEscapeReadiness.expired, Posix.classifyEscapeReadiness(false, descriptor));
    try t.expectEqual(PosixEscapeReadiness.closed_or_unavailable, Posix.classifyEscapeReadiness(true, descriptor));
    inline for (.{ poll.HUP, poll.ERR, poll.NVAL }) |closed| {
        descriptor.revents = closed;
        try t.expectEqual(PosixEscapeReadiness.closed_or_unavailable, Posix.classifyEscapeReadiness(true, descriptor));
        descriptor.revents |= poll.IN;
        try t.expectEqual(PosixEscapeReadiness.readable, Posix.classifyEscapeReadiness(true, descriptor));
    }
    descriptor.revents = poll.IN;
    try t.expectEqual(PosixEscapeReadiness.readable, Posix.classifyEscapeReadiness(true, descriptor));

    var reader = Io.Reader.fixed("suffix");
    try t.expectEqual(PosixEscapeReadiness.readable, try waitPosixEscapeByte(&reader, t.io, 35));
    try t.expectEqual(@as(u8, 's'), try reader.takeByte());
}

test "Windows fork readiness refuses partial queues and uncertain records without losing buffered suffixes" {
    const t = std.testing;
    const classify = Windows.classifyForkEscapeSnapshot;
    const Snapshot = Windows.ForkEscapeSnapshot;
    const event = struct {
        fn key(down: i32, vkey: u16, unit: u16) Windows.ConsoleEvent {
            return .{ .kind = 1, .key = .{ .down = down, .repeat = 1, .vkey = vkey, .scan = 0, .unit = unit, .flags = 0 } };
        }
    }.key;
    var non_key = std.mem.zeroes(Windows.ConsoleEvent);
    non_key.kind = 4;
    const modifier = event(1, 0x10, 0);
    const release = event(0, 'A', 'a');
    const unknown = event(1, 0x90, 0);
    try t.expectEqual(Snapshot.no_input, classify(&.{}, true));
    try t.expectEqual(Snapshot.no_input, classify(&.{ modifier, release, non_key }, true));
    try t.expectEqual(Snapshot.inconclusive, classify(&.{ modifier, release }, false));
    try t.expectEqual(Snapshot.inconclusive, classify(&.{unknown}, true));
    try t.expectEqual(Snapshot.inconclusive, classify(&.{event(0, 0x12, 'a')}, true));
    try t.expectEqual(Snapshot.readable, classify(&.{ modifier, event(1, 0x26, 0) }, true));
    try t.expectEqual(Snapshot.readable, classify(&.{ unknown, event(1, 'B', 'b') }, false));
    try t.expectEqual(Snapshot.readable, classify(&.{event(1, 0x1b, 0x1b)}, true));

    var suffix = Io.Reader.fixed("[A");
    try t.expectEqual(OwnedEscapeReadiness.readable, try waitOwnedForkEscapeByte(&suffix, t.io, 35));
    try t.expectEqual(@as(u8, '['), try suffix.takeByte());
    try t.expectEqual(@as(u8, 'A'), try suffix.takeByte());
    if (comptime os == .windows)
        try t.expectEqual(OwnedEscapeReadiness.closed_or_unavailable, try waitOwnedForkEscapeByte(&suffix, t.io, 35));
}

/// No global signal handler and no background keyboard reader. While waiting
/// on HTTP, consume only a complete leading Ctrl+C or explicit function key.
/// Typed-ahead prompts and bracketed pastes stay queued for the editor.
pub const Foreground = struct {
    reader: *Io.Reader,
    interrupts: ?*const InterruptBindings = null,
    keyboard: ?Keyboard = null,

    pub fn monitor(self: *Foreground) @import("../agent/loop.zig").RequestMonitor {
        return .{ .context = self, .enter = enter, .poll = poll, .leave = leave };
    }

    fn enter(raw: *anyopaque, io: Io) bool {
        const self: *Foreground = @ptrCast(@alignCast(raw));
        std.debug.assert(self.keyboard == null);
        self.keyboard = Keyboard.enter(io) orelse return false;
        return true;
    }
    fn poll(raw: *anyopaque) !bool {
        const self: *Foreground = @ptrCast(@alignCast(raw));
        const bindings: InterruptBindings = if (self.interrupts) |map| map.* else .{};
        if (self.reader.bufferedLen() != 0) return consumeInterrupt(self.reader, bindings);
        return Keyboard.interrupt(self.reader, bindings);
    }
    fn leave(raw: *anyopaque) !void {
        const self: *Foreground = @ptrCast(@alignCast(raw));
        if (self.keyboard) |keyboard| try keyboard.restore();
        self.keyboard = null;
    }
};

test "foreground cancellation does not intercept typed ahead prompts or paste blocks" {
    var reader = Io.Reader.fixed("\x03later\r");
    var foreground = Foreground{ .reader = &reader };
    const driver = foreground.monitor();
    try std.testing.expect(try driver.poll(driver.context));
    try std.testing.expect(!try driver.poll(driver.context));
    try std.testing.expectEqualStrings("later\r", reader.buffered());
    var pasted = Io.Reader.fixed("\x1b[200~\x03\x1b[201~");
    foreground.reader = &pasted;
    try std.testing.expect(!try driver.poll(driver.context));
    try std.testing.expectEqual(@as(u8, 0x1b), try pasted.takeByte());

    var map: InterruptBindings = .{};
    map.functions[5] = true; // F7
    foreground.interrupts = &map;
    var complete = Io.Reader.fixed("\x1b[18~later\r");
    foreground.reader = &complete;
    try std.testing.expect(try driver.poll(driver.context));
    try std.testing.expectEqualStrings("later\r", complete.buffered());
    for ([_][]const u8{ "text\x1b[18~", "\x1b[18", "\x1b[200~\x1b[18~\x1b[201~" }) |bytes| {
        var typed = Io.Reader.fixed(bytes);
        foreground.reader = &typed;
        try std.testing.expect(!try driver.poll(driver.context));
        try std.testing.expectEqualStrings(bytes, typed.buffered());
    }
}
