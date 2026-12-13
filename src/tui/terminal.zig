//! Temporary, foreground-only keyboard mode for the interactive editor.
//! No code-page, terminal profile or signal-handler changes. Restore the
//! original input settings before running a provider, tool or local command.
const std = @import("std");
const Io = std.Io;
const os = @import("builtin").os.tag;
const supported_posix = switch (os) {
    .linux, .macos, .freebsd, .openbsd, .netbsd => true,
    else => false,
};

pub const Keyboard = if (os == .windows) Windows else if (supported_posix) Posix else Unsupported;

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
            if (Windows.WriteConsoleW(Io.File.stdout().handle, units[offset..].ptr, @intCast(count - offset), &written, null) == 0 or written == 0 or written > count - offset) return error.WriteFailed;
            offset += written;
        }
        rest = rest[n..];
    }
}

const Posix = struct {
    saved: std.posix.termios,
    columns: usize,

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
        _ = io.operate(.{ .device_io_control = .{
            .file = .stdout(),
            .code = std.posix.T.IOCGWINSZ,
            .arg = &size,
        } }) catch return null;
        std.posix.tcsetattr(handle, .NOW, next) catch return null;
        return .{ .saved = saved, .columns = if (size.col > 0) size.col else 80 };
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

    // The line reader and editor consume bytes one scalar at a time. Retain
    // the rest of a console burst across consecutive interactive prompts.
    fn consoleStream(reader: *Io.Reader, _: *Io.Writer, _: Io.Limit) Io.Reader.StreamError!usize {
        if (reader.bufferedLen() != 0 or reader.buffer.len < 4096) return error.ReadFailed;
        var chars: [1025]u16 = undefined;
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
        if (width <= 0) return null;
        const next = (input & ~@as(u32, processed | line | echo)) | vt_input;
        if (SetConsoleMode(stdin, next) == 0) return null;
        return .{ .saved = input, .columns = @intCast(width) };
    }

    pub fn restore(self: Windows) !void {
        if (SetConsoleMode(Io.File.stdin().handle, self.saved) == 0) return error.TerminalRestoreFailed;
    }
};

const Unsupported = struct {
    columns: usize = 80,
    pub fn enter(_: Io) ?Unsupported {
        return null;
    }
    pub fn restore(_: Unsupported) !void {}
};
