//! Private ConPTY driver for the integration suite, not used by the runtime.
const std = @import("std");
const win = std.os.windows;
const Io = std.Io;
const Case = @import("case.zig");
const proc = @import("process.zig");
const driving = @import("terminal_drive.zig");
const H = win.HANDLE;
const ProcInfo = extern struct { process: H, thread: H, pid: u32, tid: u32 };
const Coord = extern struct { x: i16, y: i16 };
const WindowRect = extern struct { left: i16, top: i16, right: i16, bottom: i16 };
const ConsoleScreenBufferInfo = extern struct {
    size: Coord,
    cursor: Coord,
    attributes: u16,
    window: WindowRect,
    max_window_size: Coord,
};
const KeyEvent = extern struct {
    down: i32,
    repeats: u16,
    virtual_key: u16,
    scan_code: u16,
    unicode_char: u16,
    controls: u32,
};
const InputRecord = extern struct {
    kind: u16,
    event: extern union { key: KeyEvent, reserved: [16]u8 },
};
comptime {
    if (@sizeOf(KeyEvent) != 16 or @offsetOf(InputRecord, "event") != 4 or @sizeOf(InputRecord) != 20)
        @compileError("Windows synthetic console input layout");
}
const Startup = extern struct {
    cb: u32,
    reserved: ?[*:0]u16 = null,
    desktop: ?[*:0]u16 = null,
    title: ?[*:0]u16 = null,
    x: u32 = 0,
    y: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    columns: u32 = 0,
    rows: u32 = 0,
    fill: u32 = 0,
    flags: u32 = 0,
    show: u16 = 0,
    reserved_size: u16 = 0,
    reserved_data: ?[*]u8 = null,
    stdin: ?H = null,
    stdout: ?H = null,
    stderr: ?H = null,
};
const StartupEx = extern struct { startup: Startup, attrs: *anyopaque };
const Options = driving.Options;

extern "kernel32" fn CreatePipe(reader: *H, writer: *H, attributes: ?*const anyopaque, size: u32) callconv(.winapi) i32;
extern "kernel32" fn CreatePseudoConsole(size: Coord, input: H, output: H, flags: u32, console: *H) callconv(.winapi) i32;
extern "kernel32" fn ClosePseudoConsole(console: H) callconv(.winapi) void;
extern "kernel32" fn ResizePseudoConsole(console: H, size: Coord) callconv(.winapi) i32;
extern "kernel32" fn InitializeProcThreadAttributeList(list: ?*anyopaque, count: u32, flags: u32, size: *usize) callconv(.winapi) i32;
extern "kernel32" fn DeleteProcThreadAttributeList(list: *anyopaque) callconv(.winapi) void;
extern "kernel32" fn UpdateProcThreadAttribute(list: *anyopaque, flags: u32, attribute: usize, value: ?*anyopaque, size: usize, previous: ?*anyopaque, returned: ?*usize) callconv(.winapi) i32;
extern "kernel32" fn CreateProcessW(application: [*:0]const u16, command: [*:0]u16, process_attrs: ?*anyopaque, thread_attrs: ?*anyopaque, inherit: i32, flags: u32, env: [*]const u16, cwd: [*:0]const u16, startup: *const Startup, info: *ProcInfo) callconv(.winapi) i32;
extern "kernel32" fn TerminateProcess(process: H, code: u32) callconv(.winapi) i32;
extern "kernel32" fn WaitForSingleObject(object: H, millis: u32) callconv(.winapi) u32;
extern "kernel32" fn GetExitCodeProcess(process: H, status: *u32) callconv(.winapi) i32;
extern "kernel32" fn GetStdHandle(handle: u32) callconv(.winapi) ?H;
extern "kernel32" fn GetConsoleProcessList(processes: [*]u32, count: u32) callconv(.winapi) u32;
extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
extern "kernel32" fn GetConsoleMode(handle: H, mode: *u32) callconv(.winapi) i32;
extern "kernel32" fn WriteConsoleInputW(handle: H, records: [*]const InputRecord, count: u32, written: *u32) callconv(.winapi) i32;
extern "kernel32" fn PeekConsoleInputW(handle: H, records: [*]InputRecord, count: u32, read: *u32) callconv(.winapi) i32;
extern "kernel32" fn GetConsoleScreenBufferInfo(handle: H, info: *ConsoleScreenBufferInfo) callconv(.winapi) i32;
const ConsoleCell = extern struct { unit: u16, attributes: u16 };
extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, security: ?*const anyopaque, creation: u32, flags: u32, template: ?H) callconv(.winapi) H;
extern "kernel32" fn ReadConsoleOutputW(handle: H, cells: [*]ConsoleCell, size: Coord, origin: Coord, region: *WindowRect) callconv(.winapi) i32;
extern "kernel32" fn SwitchToThread() callconv(.winapi) i32;
extern "kernel32" fn ExitProcess(exit_code: u32) callconv(.winapi) noreturn;
extern "kernel32" fn SetStdHandle(handle: u32, value: ?H) callconv(.winapi) i32;
extern "kernel32" fn SetHandleInformation(handle: H, mask: u32, flags: u32) callconv(.winapi) i32;
extern "kernel32" fn CloseHandle(handle: H) callconv(.winapi) i32;
extern "kernel32" fn PeekNamedPipe(pipe: H, buffer: ?*anyopaque, size: u32, read: ?*u32, remaining: ?*u32, message: ?*u32) callconv(.winapi) i32;
extern "kernel32" fn ReadFile(file: H, bytes: [*]u8, len: u32, read: *u32, overlapped: ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn WriteFile(file: H, bytes: [*]const u8, len: u32, sent: *u32, overlapped: ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;

const wait_object = 0;
const wait_timeout = 258;
const broken_pipe = 109;
const no_data = 232;
const pseudoconsole_attribute = 0x00020016;
const startup_extended = 0x00080000;
const environment_unicode = 0x00000400;
const output_cap = 1024 * 1024;
const stdin_id: u32 = @bitCast(@as(i32, -10));
const out_id: u32 = @bitCast(@as(i32, -11));
const err_id: u32 = @bitCast(@as(i32, -12));

const Pipe = struct {
    read: ?H,
    write: ?H,

    fn create() !Pipe {
        var reader: H = undefined;
        var writer: H = undefined;
        if (CreatePipe(&reader, &writer, null, 0) == 0) return error.CreatePipeFailed;
        return .{ .read = reader, .write = writer };
    }

    fn close(p: *Pipe) void {
        drop(&p.read);
        drop(&p.write);
    }
};

fn drop(fd: *?H) void {
    if (fd.*) |f| _ = CloseHandle(f);
    fd.* = null;
}

fn commandLine(ctx: *const Case, args: []const []const u8) ![:0]u16 {
    var buffer: std.ArrayList(u8) = .empty;
    for (args, 0..) |arg, i| {
        if (std.mem.indexOfScalar(u8, arg, 0) != null) return error.InvalidCommandLine;
        if (i != 0) try buffer.append(ctx.a, ' ');
        try buffer.append(ctx.a, '"');
        var slashes: usize = 0;
        for (arg) |ch| {
            if (ch == '\\') {
                slashes += 1;
                continue;
            }
            const n = if (ch == '"') 2 * slashes + 1 else slashes;
            for (0..n) |_| try buffer.append(ctx.a, '\\');
            slashes = 0;
            try buffer.append(ctx.a, ch);
        }
        if (arg.len != 0) for (0..2 * slashes) |_| {
            try buffer.append(ctx.a, '\\');
        };
        try buffer.append(ctx.a, '"');
    }
    return std.unicode.utf8ToUtf16LeAllocZ(ctx.a, buffer.items);
}

fn environmentBlock(ctx: *const Case) ![]const u16 {
    const Row = struct {
        key: []const u8,
        value: []const u8,

        fn less(_: void, a: @This(), b: @This()) bool {
            return std.ascii.orderIgnoreCase(a.key, b.key) == .lt;
        }
    };
    var pairs: std.ArrayList(Row) = .empty;
    var iter = ctx.env.iterator();
    while (iter.next()) |value| {
        const key = value.key_ptr.*;
        const item = value.value_ptr.*;
        if (key.len == 0 or std.mem.indexOfAny(u8, key, "=\x00") != null or std.mem.indexOfScalar(u8, item, 0) != null)
            return error.InvalidFixtureEnvironment;
        try pairs.append(ctx.a, .{ .key = key, .value = item });
    }
    std.mem.sort(Row, pairs.items, {}, Row.less);
    var block: std.ArrayList(u16) = .empty;
    for (pairs.items) |pair| {
        const kv = try std.fmt.allocPrint(ctx.a, "{s}={s}", .{ pair.key, pair.value });
        const utf16 = try std.unicode.utf8ToUtf16LeAllocZ(ctx.a, kv);
        try block.appendSlice(ctx.a, utf16[0 .. utf16.len + 1]);
    }
    if (block.items.len == 0) try block.append(ctx.a, 0);
    try block.append(ctx.a, 0);
    return block.items;
}

fn launch(ctx: *const Case, console: H, options: Options) !ProcInfo {
    var args: std.ArrayList([]const u8) = .empty;
    try args.append(ctx.a, ctx.binary);
    if (try driving.mappedThinkingArgs(ctx, options)) |mapped| {
        try args.appendSlice(ctx.a, mapped);
    } else if (options.fixture_url) |url| {
        if (!Case.localBase(url)) return error.NonLoopbackFixture;
        try args.appendSlice(ctx.a, &.{
            "--provider", "openai",   "--base-url",           url,    "--api-key", "dummy",
            "--no-tools", "--stream", "--request-timeout-ms", "6000",
        });
    } else try args.appendSlice(ctx.a, &.{ "--offline", "--mock-script", try ctx.path("answers.json") });
    try args.append(ctx.a, "-i");
    if (options.resume_mode) try args.append(ctx.a, "--resume") else if (options.no_session)
        try args.append(ctx.a, "--no-session")
    else
        try args.appendSlice(ctx.a, &.{ "--session", options.session });
    try args.appendSlice(ctx.a, &.{ "--tui-mode", "fullscreen" });
    try args.appendSlice(ctx.a, options.flags);

    return launchInConsole(ctx, console, args.items);
}

fn launchInConsole(ctx: *const Case, console: H, args: []const []const u8) !ProcInfo {
    const command = try commandLine(ctx, args);
    const executable = try std.unicode.utf8ToUtf16LeAllocZ(ctx.a, args[0]);
    const cwd = try std.unicode.utf8ToUtf16LeAllocZ(ctx.a, ctx.root);
    const environment = try environmentBlock(ctx);

    var size: usize = 0;
    _ = InitializeProcThreadAttributeList(null, 1, 0, &size);
    if (size == 0 or size > 4096) return error.BadPseudoConsoleAttributeSize;
    const memory = try ctx.a.alignedAlloc(u8, .of(usize), size);
    if (InitializeProcThreadAttributeList(memory.ptr, 1, 0, &size) == 0) return error.AttributeListInitFailed;
    defer DeleteProcThreadAttributeList(memory.ptr);
    if (UpdateProcThreadAttribute(memory.ptr, 0, pseudoconsole_attribute, console, @sizeOf(H), null, null) == 0)
        return error.SetPseudoConsoleAttributeFailed;
    const startup: StartupEx = .{ .startup = .{ .cb = @sizeOf(StartupEx) }, .attrs = memory.ptr };

    // The caller is our private test executable. Restore its own redirected
    // std handle table immediately, never close the saved host handles.
    const handles = [_]u32{ stdin_id, out_id, err_id };
    const saved = [_]?H{ GetStdHandle(stdin_id), GetStdHandle(out_id), GetStdHandle(err_id) };
    defer for (handles, saved) |handle, value| {
        _ = SetStdHandle(handle, value);
    };
    for (handles) |id| if (SetStdHandle(id, null) == 0) return error.HideFixtureHandlesFailed;
    var info: ProcInfo = undefined;
    if (CreateProcessW(executable, command, null, null, 0, startup_extended | environment_unicode, environment.ptr, cwd, &startup.startup, &info) == 0)
        return error.PseudoConsoleProcessFailed;
    return info;
}

const ViewportProbe = struct {
    process: H,
    requested: driving.Size,
};

fn viewportReceipt(columns: u16, rows: u16) u32 {
    return 0x4350_0000 | (@as(u32, columns) << 8) | @as(u32, rows);
}

/// Private runner entry point, attached to the same owned pseudoconsole.
/// Observe the window rectangle that the real editor queries. No keyboard
/// reads, console writes, mode changes or fallback to the requested size.
pub fn observeViewport(io: Io, columns_arg: []const u8, rows_arg: []const u8) !void {
    const columns = try std.fmt.parseInt(u16, columns_arg, 10);
    const rows = try std.fmt.parseInt(u16, rows_arg, 10);
    if (columns == 0 or columns > 200 or rows == 0 or rows > 80) return error.InvalidObservedViewportTarget;
    const output = GetStdHandle(out_id) orelse return error.FixtureObserverMissingConsole;
    const deadline = proc.now(io, 5000);
    while (!proc.expired(io, deadline)) {
        var info: ConsoleScreenBufferInfo = undefined;
        if (GetConsoleScreenBufferInfo(output, &info) == 0) return error.FixtureObserverCannotReadViewport;
        const observed_columns = @as(i32, info.window.right) - info.window.left + 1;
        const observed_rows = @as(i32, info.window.bottom) - info.window.top + 1;
        if (observed_columns == @as(i32, columns) and observed_rows == @as(i32, rows))
            ExitProcess(viewportReceipt(@intCast(observed_columns), @intCast(observed_rows)));
        _ = SwitchToThread();
    }
    return error.FixtureObserverViewportTimedOut;
}

fn beginViewportProbe(ctx: *const Case, console: H, size: driving.Size) !ViewportProbe {
    const dimensions = [_][]const u8{
        try std.fmt.allocPrint(ctx.a, "{d}", .{size.columns}),
        try std.fmt.allocPrint(ctx.a, "{d}", .{size.rows}),
    };
    const info = try launchInConsole(ctx, console, &.{ ctx.runner, "--fixture-observe-conpty-viewport", dimensions[0], dimensions[1] });
    _ = CloseHandle(info.thread);
    return .{ .process = info.process, .requested = size };
}

fn viewportAcknowledged(probe: *?ViewportProbe) !bool {
    const pending = probe.* orelse return true;
    switch (WaitForSingleObject(pending.process, 0)) {
        wait_object => {
            var receipt: u32 = 0;
            const valid = GetExitCodeProcess(pending.process, &receipt) != 0 and
                receipt == viewportReceipt(pending.requested.columns, pending.requested.rows);
            _ = CloseHandle(pending.process);
            probe.* = null;
            if (!valid) return error.PseudoConsoleResizeNotAcknowledged;
            std.debug.print("ConPTY fixture viewport acknowledged: {d}x{d}\n", .{ pending.requested.columns, pending.requested.rows });
            return true;
        },
        wait_timeout => return false,
        else => return error.PseudoConsoleResizeObserverWaitFailed,
    }
}

fn closeViewportProbe(probe: ?ViewportProbe) void {
    if (probe) |pending| {
        if (WaitForSingleObject(pending.process, 0) != wait_object) {
            _ = TerminateProcess(pending.process, 125);
            _ = WaitForSingleObject(pending.process, 5000);
        }
        _ = CloseHandle(pending.process);
    }
}

fn drain(ctx: *Case, pipe: H, output: *std.ArrayList(u8), discard: bool) !bool {
    var ready: u32 = 0;
    if (PeekNamedPipe(pipe, null, 0, null, &ready, null) == 0) {
        return switch (GetLastError()) {
            broken_pipe, no_data => false,
            else => error.PseudoConsolePeekFailed,
        };
    }
    if (ready == 0) return false;
    var data: [4096]u8 = undefined;
    var got: u32 = 0;
    if (ReadFile(pipe, &data, @min(ready, data.len), &got, null) == 0) return error.PseudoConsoleReadFailed;
    if (!discard) {
        if (got > output_cap - output.items.len) return error.PseudoConsoleOutputLimit;
        try output.appendSlice(ctx.a, data[0..got]);
    }
    return got != 0;
}

const CloseTask = struct {
    console: H,
    done: std.atomic.Value(bool) = .init(false),
    fn run(task: *@This()) void {
        // Older Windows ClosePseudoConsole can wait for the host to flush.
        ClosePseudoConsole(task.console);
        task.done.store(true, .release);
    }
};

fn closeAndDrain(ctx: *Case, console: H, output_pipe: *?H, output: *std.ArrayList(u8), retain: bool) !void {
    return closeAndDrainWithEof(ctx, console, output_pipe, output, retain, false);
}

fn closeAndDrainWithEof(ctx: *Case, console: H, output_pipe: *?H, output: *std.ArrayList(u8), retain: bool, require_eof: bool) !void {
    var task: CloseTask = .{ .console = console };
    const thread = std.Thread.spawn(.{}, CloseTask.run, .{&task}) catch |err| {
        drop(output_pipe);
        ClosePseudoConsole(console);
        return err;
    };
    defer thread.join();
    errdefer drop(output_pipe);
    const deadline = proc.now(ctx.io, 2000);
    while (!proc.expired(ctx.io, deadline)) {
        const chunk = try drain(ctx, output_pipe.*.?, output, !retain);
        if (!chunk and task.done.load(.acquire)) {
            if (!require_eof) return;
            // A temporarily empty pipe or ERROR_NO_DATA is not EOF.
            if (PeekNamedPipe(output_pipe.*.?, null, 0, null, null, null) == 0) {
                switch (GetLastError()) {
                    broken_pipe => return,
                    no_data => {},
                    else => return error.PseudoConsolePeekFailed,
                }
            }
        }
        if (!chunk) try Io.sleep(ctx.io, .fromMilliseconds(2), .awake);
    }
    return error.PseudoConsoleTailTimeout;
}

const Result = struct { output: []const u8, term: std.process.Child.Term };
pub const IdleComposerProof = enum { transport_pilot, repaint };
const ComposerObservation = enum { mode, wide, narrow, short, empty, transcript_empty, mapped_thinking_empty };
const ComposerModeFailure = enum(u8) {
    process_list = 1,
    ownership,
    input_missing,
    input_invalid,
    active_output_open,
    input_mode,
    output_mode,
    input_mode_range,
    output_mode_range,
};

fn exitComposerModeFailure(operation: ComposerModeFailure, detail: u32) noreturn {
    // The low 16 bits are diagnostic only; 65535 denotes a saturated value.
    ExitProcess(0x4700_0000 | (@as(u32, @intFromEnum(operation)) << 16) | @min(detail, 0xffff));
}

fn reportComposerModeFailure(code: u32) void {
    if (code & 0xff00_0000 == 0x4700_0000) {
        const operation = (code >> 16) & 0xff;
        inline for (std.meta.fields(ComposerModeFailure)) |field| {
            if (operation == field.value) {
                std.debug.print("ConPTY composer mode observer: {s} detail16={d}\n", .{ field.name, code & 0xffff });
                return;
            }
        }
    }
    std.debug.print("ConPTY composer mode observer: unexpected_exit receipt=0x{x}\n", .{code});
}
const ComposerShape = struct {
    columns: i16,
    rows: i16,
    prior: ?[]const u8 = null,
    active_prefix: []const u8,
    caret_unit: u16,
};

fn composerShape(which: ComposerObservation) ComposerShape {
    return switch (which) {
        .mode => unreachable,
        .wide => .{ .columns = 100, .rows = 30, .active_prefix = "| abcdefghijklmnopqrstuvwx", .caret_unit = 0xe9 },
        .narrow => .{ .columns = 25, .rows = 30, .prior = ": abcdefghijklmnopqrst", .active_prefix = "| uvwx", .caret_unit = 0xe9 },
        .short => .{ .columns = 25, .rows = 7, .active_prefix = "| <efghijklmnopqrstuvwx", .caret_unit = '>' },
        .empty => .{ .columns = 25, .rows = 7, .active_prefix = "> ", .caret_unit = ' ' },
        .transcript_empty => .{ .columns = 85, .rows = 12, .active_prefix = "> ", .caret_unit = ' ' },
        .mapped_thinking_empty => .{ .columns = 100, .rows = 30, .active_prefix = "> ", .caret_unit = ' ' },
    };
}

fn composerFrameReceipt(which: ComposerObservation) u32 {
    return 0x4352_0000 | @as(u32, @intFromEnum(which));
}

fn reversedColors(colors: u8) u8 {
    return (colors << 4) | (colors >> 4);
}

fn cellColors(cell: ConsoleCell) u8 {
    const colors: u8 = @truncate(cell.attributes);
    // ReadConsoleOutputW may expose the reverse attribute rather than
    // swapping its stored foreground/background nibbles.
    return if (cell.attributes & 0x4000 != 0) reversedColors(colors) else colors;
}

fn sameComposerRow(cells: []const ConsoleCell, prefix: []const u8, caret: ?u16) bool {
    if (prefix.len + @as(usize, if (caret == null) 0 else 1) > cells.len) return false;
    for (cells, 0..) |cell, i| {
        const unit: u16 = if (i < prefix.len) prefix[i] else if (i == prefix.len) caret orelse ' ' else ' ';
        if (cell.unit != unit) return false;
    }
    return true;
}

fn currentComposerFrame(input: H, output: H, shape: ComposerShape) !bool {
    var before: ConsoleScreenBufferInfo = undefined;
    if (GetConsoleScreenBufferInfo(output, &before) == 0) return error.FixtureObserverCannotReadViewport;
    const actual_cols = @as(i32, before.window.right) - before.window.left + 1;
    const actual_rows = @as(i32, before.window.bottom) - before.window.top + 1;
    if (actual_cols != shape.columns or actual_rows != shape.rows or
        @as(i32, before.cursor.x) - before.window.left != @as(i32, @intCast(shape.active_prefix.len)) or
        before.cursor.y < before.window.top or before.cursor.y > before.window.bottom) return false;
    const two_rows = shape.prior != null;
    if (two_rows and before.cursor.y == before.window.top) return false;
    const requested: WindowRect = .{
        .left = before.window.left,
        .top = before.cursor.y - @as(i16, if (two_rows) 1 else 0),
        .right = before.window.right,
        .bottom = before.cursor.y,
    };
    var delivered = requested;
    var cells: [200]ConsoleCell = undefined; // at most two exact rows of at most 100 cells
    if (ReadConsoleOutputW(output, &cells, .{ .x = shape.columns, .y = if (two_rows) 2 else 1 }, .{ .x = 0, .y = 0 }, &delivered) == 0)
        ExitProcess(0x4353_0000 | @as(u32, @min(GetLastError(), 0xffff)));
    var after: ConsoleScreenBufferInfo = undefined;
    if (GetConsoleScreenBufferInfo(output, &after) == 0) return error.FixtureObserverCannotReadViewport;
    if (!std.meta.eql(requested, delivered) or !std.meta.eql(before.window, after.window) or
        !std.meta.eql(before.cursor, after.cursor)) return false;
    const mode = try actualConsoleMode(input);
    if (mode & 7 != 0 or mode & 0x0200 == 0) return false;
    const cols: usize = @intCast(shape.columns);
    const offset = if (two_rows) cols else 0;
    if (shape.prior) |prior| {
        if (!sameComposerRow(cells[0..cols], prior, null)) return false;
    }
    const active = cells[offset .. offset + cols];
    if (!sameComposerRow(active, shape.active_prefix, shape.caret_unit)) return false;
    const at = shape.active_prefix.len;
    const plain = cellColors(active[at - 1]);
    // Assert both the caret cell and return to normal style in its row.
    return plain != reversedColors(plain) and cellColors(active[at]) == reversedColors(plain) and
        cellColors(active[at + 1]) == plain;
}

fn openActiveComposerOutput(which: ComposerObservation) !H {
    // GetStdHandle may point at the inherited normal buffer after entering
    // the alternate screen. CONOUT$ opens the currently active one.
    const active = [_:0]u16{ 'C', 'O', 'N', 'O', 'U', 'T', '$' };
    const handle = CreateFileW(&active, 0x8000_0000, 3, null, 3, 0, null); // GENERIC_READ, OPEN_EXISTING
    if (@intFromPtr(handle) == std.math.maxInt(usize)) {
        if (which == .mode) exitComposerModeFailure(.active_output_open, GetLastError());
        return error.FixtureObserverMissingActiveBuffer;
    }
    return handle;
}

/// Private, pass/fail-only console reader. It never writes to the console,
/// reads input records, changes modes, or returns screen text.
pub fn observeIdleComposer(io: Io, phase: []const u8, pi_arg: []const u8) !void {
    const which = std.meta.stringToEnum(ComposerObservation, phase) orelse return error.UnknownOwnedComposerObservation;
    const pi_pid = try std.fmt.parseInt(u32, pi_arg, 10);
    const mine = GetCurrentProcessId();
    var clients: [3]u32 = undefined;
    const count = GetConsoleProcessList(&clients, clients.len);
    if (which == .mode and count == 0) exitComposerModeFailure(.process_list, GetLastError());
    const owned = if (which == .mode)
        pi_pid == 0 and count == 1 and clients[0] == mine
    else
        pi_pid != 0 and pi_pid != mine and count == 2 and
            ((clients[0] == mine and clients[1] == pi_pid) or (clients[1] == mine and clients[0] == pi_pid));
    if (!owned) {
        if (which == .mode) exitComposerModeFailure(.ownership, count);
        return error.FixtureExpectedAnExclusiveOwnedConsole;
    }
    const input = GetStdHandle(stdin_id) orelse {
        if (which == .mode) exitComposerModeFailure(.input_missing, 0);
        return error.FixtureExpectedConsoleInput;
    };
    if (which == .mode and @intFromPtr(input) == std.math.maxInt(usize))
        exitComposerModeFailure(.input_invalid, GetLastError());
    const output = try openActiveComposerOutput(which);
    defer _ = CloseHandle(output);
    if (which == .mode) {
        var in_mode: u32 = 0;
        var out_mode: u32 = 0;
        if (GetConsoleMode(input, &in_mode) == 0) exitComposerModeFailure(.input_mode, GetLastError());
        if (GetConsoleMode(output, &out_mode) == 0) exitComposerModeFailure(.output_mode, GetLastError());
        if (in_mode > 0x7ff) exitComposerModeFailure(.input_mode_range, in_mode);
        if (out_mode > 0x7ff) exitComposerModeFailure(.output_mode_range, out_mode);
        ExitProcess(0x4600_0000 | in_mode | (out_mode << 11));
    }
    const shape = composerShape(which);
    const deadline = proc.now(io, 4000);
    while (!proc.expired(io, deadline)) {
        if (try currentComposerFrame(input, output, shape)) ExitProcess(composerFrameReceipt(which));
        try Io.sleep(io, .fromMilliseconds(2), .awake);
    }
    return error.FixtureObserverNeverSawCurrentComposerFrame;
}

fn waitComposerObserver(ctx: *Case, console: H, pipe: H, capture: *std.ArrayList(u8), overall: Io.Clock.Timestamp, which: ComposerObservation, pi_pid: u32) !u32 {
    const literal_pid = try std.fmt.allocPrint(ctx.a, "{d}", .{pi_pid});
    const child = try launchInConsole(ctx, console, &.{ ctx.runner, "--fixture-observe-conpty-composer", @tagName(which), literal_pid });
    _ = CloseHandle(child.thread);
    defer _ = CloseHandle(child.process);
    var ended = false;
    defer if (!ended) {
        _ = TerminateProcess(child.process, 125);
        _ = WaitForSingleObject(child.process, 5000);
    };
    const local = proc.now(ctx.io, 5000);
    while (!proc.expired(ctx.io, local) and !proc.expired(ctx.io, overall)) {
        const chunk = try drain(ctx, pipe, capture, false);
        switch (WaitForSingleObject(child.process, 0)) {
            wait_object => {
                ended = true;
                var code: u32 = 0;
                if (GetExitCodeProcess(child.process, &code) == 0) {
                    if (which == .mode)
                        std.debug.print("ConPTY composer mode observer: exit_query win32={d}\n", .{GetLastError()});
                    return error.PseudoConsoleStatusFailed;
                }
                if (which == .mode) {
                    if (code & 0xffc0_0000 != 0x4600_0000) {
                        reportComposerModeFailure(code);
                        return error.FixtureObserverCannotReadOwnedMode;
                    }
                } else {
                    if (code & 0xffff_0000 == 0x4353_0000) {
                        std.debug.print("ConPTY composer frame observer: read_cells detail16={d}\n", .{code & 0xffff});
                        return error.FixtureObserverCannotReadComposerCells;
                    }
                    if (code != composerFrameReceipt(which)) return error.FixtureObserverNeverSawCurrentComposerFrame;
                }
                return code;
            },
            wait_timeout => {},
            else => return error.PseudoConsoleWaitFailed,
        }
        if (!chunk) try Io.sleep(ctx.io, .fromMilliseconds(2), .awake);
    }
    return error.FixtureComposerObserverTimedOut;
}

// A bounded passive decoder for the fixture's owned ConPTY output. Only
// complete 7-bit control tokens can change state; no payload is logged.
const ComposerWire = struct {
    offset: usize = 0,
    alternate: Mode = .{},
    paste: Mode = .{},
    shown: Mode = .{},

    const Mode = struct {
        value: ?bool = null,
        at: usize = 0,

        fn has(self: Mode, expected: bool, since: usize) bool {
            return (self.value orelse return false) == expected and self.at >= since;
        }
    };

    fn matches(self: ComposerWire, active: bool, since: usize) bool {
        return self.alternate.has(active, since) and self.paste.has(active, since) and self.shown.has(!active, since);
    }

    fn observeCsi(self: *ComposerWire, body: []const u8, final: u8, at: usize) !void {
        if (final == 'p' and std.mem.eql(u8, body, "!")) return error.UnexpectedOwnedComposerWire;
        if (body.len == 0 or body[0] != '?') return;
        if (final != 'h' and final != 'l' and final != 's' and final != 'r') return;
        var params = std.mem.splitScalar(u8, body[1..], ';');
        const next: Mode = .{ .value = final == 'h', .at = at };
        while (params.next()) |word| {
            if (word.len == 0) return error.UnexpectedOwnedComposerWire;
            for (word) |byte| if (byte < '0' or byte > '9') return error.UnexpectedOwnedComposerWire;
            const mode = std.fmt.parseInt(u16, word, 10) catch return error.UnexpectedOwnedComposerWire;
            switch (mode) {
                47, 1047 => return error.UnexpectedOwnedComposerWire,
                25, 1049, 2004 => {
                    if (final != 'h' and final != 'l') return error.UnexpectedOwnedComposerWire;
                    switch (mode) {
                        25 => self.shown = next,
                        1049 => {
                            // Even a repeated 1049 set creates a new alternate screen.
                            if (final == 'h' or self.alternate.value != next.value) self.shown = .{};
                            self.alternate = next;
                        },
                        2004 => self.paste = next,
                        else => unreachable,
                    }
                },
                else => {},
            }
        }
    }

    fn scan(self: *ComposerWire, bytes: []const u8) !bool {
        while (std.mem.indexOfScalar(u8, bytes[self.offset..], 0x1b)) |skipped| {
            self.offset += skipped;
            var at = self.offset + 1;
            if (at == bytes.len) return false;
            switch (bytes[at]) {
                '[' => {
                    at += 1;
                    const body = at;
                    while (at < bytes.len and bytes[at] >= 0x20 and bytes[at] <= 0x3f) : (at += 1) {
                        if (at - body >= 64) return error.UnexpectedOwnedComposerWire;
                    }
                    if (at == bytes.len) return false;
                    if (bytes[at] < 0x40 or bytes[at] > 0x7e) return error.UnexpectedOwnedComposerWire;
                    try self.observeCsi(bytes[body..at], bytes[at], self.offset);
                },
                ']', 'P', 'X', '^', '_' => {
                    const osc = bytes[at] == ']';
                    at += 1;
                    while (at < bytes.len) : (at += 1) {
                        if (osc and bytes[at] == 7) break;
                        if (bytes[at] == 0x1b) {
                            at += 1;
                            if (at == bytes.len) return false;
                            if (bytes[at] != '\\') return error.UnexpectedOwnedComposerWire;
                            break;
                        }
                    } else return false;
                },
                'c' => return error.UnexpectedOwnedComposerWire,
                else => {
                    while (at < bytes.len and bytes[at] >= 0x20 and bytes[at] <= 0x2f) : (at += 1) {}
                    if (at == bytes.len) return false;
                    if (bytes[at] < 0x30 or bytes[at] > 0x7e) return error.UnexpectedOwnedComposerWire;
                },
            }
            self.offset = at + 1;
        }
        self.offset = bytes.len;
        return true;
    }
};

fn waitComposerWire(ctx: *Case, pipe: H, capture: *std.ArrayList(u8), overall: Io.Clock.Timestamp, wire: *ComposerWire, active: bool, since: usize) !void {
    const local = proc.now(ctx.io, 4000);
    while (!proc.expired(ctx.io, local) and !proc.expired(ctx.io, overall)) {
        if (try drain(ctx, pipe, capture, false)) continue;
        if ((try wire.scan(capture.items)) and wire.matches(active, since)) return;
        try Io.sleep(ctx.io, .fromMilliseconds(2), .awake);
    }
    return if (active) error.FixtureComposerCursorNotHidden else error.FixtureComposerWireNotRestored;
}

fn waitComposerFrame(ctx: *Case, console: H, pipe: H, capture: *std.ArrayList(u8), overall: Io.Clock.Timestamp, wire: *ComposerWire, since: usize, which: ComposerObservation, pi_pid: u32) !void {
    _ = try waitComposerObserver(ctx, console, pipe, capture, overall, which, pi_pid);
    try waitComposerWire(ctx, pipe, capture, overall, wire, true, since);
    std.debug.print("ConPTY composer current {s}: exact cells and caret; outgoing cursor hidden\n", .{@tagName(which)});
}

fn waitComposerResize(ctx: *Case, console: H, pipe: H, capture: *std.ArrayList(u8), overall: Io.Clock.Timestamp, size: driving.Size) !void {
    if (ResizePseudoConsole(console, .{ .x = @intCast(size.columns), .y = @intCast(size.rows) }) != 0)
        return error.PseudoConsoleResizeFailed;
    var pending: ?ViewportProbe = try beginViewportProbe(ctx, console, size);
    defer closeViewportProbe(pending);
    while (!proc.expired(ctx.io, overall)) {
        const chunk = try drain(ctx, pipe, capture, false);
        if (try viewportAcknowledged(&pending)) return;
        if (!chunk) try Io.sleep(ctx.io, .fromMilliseconds(2), .awake);
    }
    return error.PseudoConsoleResizeNotAcknowledged;
}

fn writeComposerKeys(pipe: H, keys: []const u8) !u32 {
    var count: u32 = 0;
    if (keys.len == 0 or WriteFile(pipe, keys.ptr, @intCast(keys.len), &count, null) == 0 or count != keys.len)
        return error.PseudoConsoleWriteFailed;
    return count;
}

const idle_draft = "\x1b[200~abcdefghijklmnopqrstuvwx\u{00e9}\x1b[201~\x1b[D";
const idle_split_at = "\x05Z\xf0\x9f".len;
const idle_unicode_keys = "\x05Z\xf0\x9f\x99\x82q";
const idle_unicode_receipt = "\xf0\x9f\x99\x82";
const idle_status_receipt = "session id=idle-win";

/// Pilot exercises actual ConPTY ACK/cell/UTF-8 and restoration plumbing,
/// but does not accept any narrow or short draft repaint as a product pass.
pub fn runIdleComposer(ctx: *Case, archive: []const u8, url: []const u8, proof: IdleComposerProof) !Result {
    return runMode(ctx, .{
        .session = archive,
        .fixture_url = url,
        .timeout_ms = 22000,
        .stage_timeout_ms = 17000,
        .stages = &.{
            .{ .keys = idle_draft },
            // This stage is gated by both real axis ACKs and, for the
            // product witness only, both independent complete frames.
            .{ .wait_for = .{ .saw = "" }, .keys = idle_unicode_keys },
            .{ .wait_for = .{ .saw = idle_unicode_receipt }, .keys = "\x03" },
            .{ .wait_for = .{ .saw = "^C" }, .keys = "/session\r" },
            .{ .wait_for = .{ .saw = idle_status_receipt }, .keys = "/quit\r" },
        },
    }, proof);
}

pub fn run(ctx: *Case, options: Options) !Result {
    return runMode(ctx, options, null);
}

fn runMode(ctx: *Case, options: Options, proof: ?IdleComposerProof) !Result {
    if (options.mapped_thinking_fixture != null and proof != null) return error.InvalidMappedThinkingFixture;
    const fork_escape = options.windows_fork_escape;
    if (fork_escape and (proof != null or !driving.isWindowsForkEscapeFixture(options)))
        return error.InvalidWindowsForkEscapeFixture;
    const tree_escape = options.owned_tree_escape;
    if (tree_escape and (proof != null or !driving.isOwnedTreeEscapeFixture(options)))
        return error.InvalidOwnedTreeEscapeFixture;
    const label_escape = options.owned_tree_label_escape;
    if (label_escape and (proof != null or !driving.isOwnedTreeLabelEscapeFixture(options)))
        return error.InvalidOwnedTreeEscapeFixture;
    const summary_keys = options.owned_tree_summary_keys;
    if (summary_keys and (proof != null or !driving.isOwnedTreeSummaryKeysFixture(options)))
        return error.InvalidOwnedTreeEscapeFixture;
    const transcript_motion = proof == null and driving.isTranscriptMotionFixture(options);
    if (transcript_motion) try driving.checkTranscriptMotionReadinessControls(ctx.io, options);
    const mapped_thinking_runtime = options.mapped_thinking_fixture == .runtime;
    if (mapped_thinking_runtime) try driving.checkMappedThinkingReadinessControls(ctx.io, options);
    var drive = try driving.Drive.init(ctx.io, options);
    var input = try Pipe.create();
    defer input.close();
    var output = try Pipe.create();
    defer output.close();
    var console: H = undefined;
    if (CreatePseudoConsole(.{ .x = 100, .y = 30 }, input.read.?, output.write.?, 0, &console) != 0)
        return error.CreatePseudoConsoleFailed;
    drop(&input.read);
    drop(&output.write);
    var needs_close = true;
    var capture: std.ArrayList(u8) = .empty;
    defer if (needs_close) {
        drop(&input.write);
        closeAndDrain(ctx, console, &output.read, &capture, false) catch {};
    };

    const deadline = proc.now(ctx.io, options.timeout_ms);
    const initial_mode: ?u32 = if (proof != null)
        try waitComposerObserver(ctx, console, output.read.?, &capture, deadline, .mode, 0)
    else
        null;
    var wire: ComposerWire = .{};
    const composer_start = capture.items.len;

    const child = try launch(ctx, console, options);
    defer _ = CloseHandle(child.thread);
    defer _ = CloseHandle(child.process);
    var exited = false;
    defer if (!exited) {
        _ = TerminateProcess(child.process, 125);
        _ = WaitForSingleObject(child.process, 5000);
    };
    var probe: ?ViewportProbe = null;
    defer closeViewportProbe(probe);
    var cancelled_from: ?usize = null;
    var idle_axes_observed = false;
    while (!proc.expired(ctx.io, deadline)) {
        const chunk = try drain(ctx, output.read.?, &capture, false);
        const pending_keys = drive.next(ctx.io, capture.items, true, true) catch |err| {
            if (probe != null and err == error.PtyStepTimeout) return error.PseudoConsoleResizeNotAcknowledged;
            return err;
        };
        if (pending_keys) |keys| {
            if (transcript_motion and drive.index == 11) {
                if (!driving.transcriptMotionDetailReady(drive, capture.items))
                    return error.FixtureMissingFreshTranscriptDetail;
                // The detail is printed after the picker releases raw input.
                // The same exclusive observer must see the new empty raw
                // composer, not merely old prompt text in the output pipe.
                const observer_deadline = if (drive.deadline.raw.nanoseconds < deadline.raw.nanoseconds) drive.deadline else deadline;
                if (proc.expired(ctx.io, observer_deadline)) return error.PtyStepTimeout;
                std.debug.print("ConPTY transcript fresh detail: cursor={d} captured={d}\n", .{ drive.cursor, capture.items.len });
                _ = try waitComposerObserver(ctx, console, output.read.?, &capture, observer_deadline, .transcript_empty, child.pid);
                if (proc.expired(ctx.io, drive.deadline) or proc.expired(ctx.io, deadline)) return error.PtyStepTimeout;
                std.debug.print("ConPTY transcript returned composer: cursor={d} captured={d}\n", .{ drive.cursor, capture.items.len });
            }
            if ((tree_escape and (drive.index == 8 or drive.index == 11)) or (label_escape and drive.index == driving.owned_tree_label_return_stage)) {
                const expected: []const u8 = if (label_escape) "/session\r" else if (drive.index == 8) "/tree\r" else "/quit\r";
                if (!std.mem.eql(u8, keys, expected) or drive.cursor > capture.items.len)
                    return error.InvalidOwnedTreeEscapeFixture;
                const observer_deadline = if (drive.deadline.raw.nanoseconds < deadline.raw.nanoseconds) drive.deadline else deadline;
                if (proc.expired(ctx.io, observer_deadline)) return error.PtyStepTimeout;
                _ = try waitComposerObserver(ctx, console, output.read.?, &capture, observer_deadline, .mapped_thinking_empty, child.pid);
                if (proc.expired(ctx.io, drive.deadline) or proc.expired(ctx.io, deadline)) return error.PtyStepTimeout;
                std.debug.print("ConPTY tree returned empty composer before later keys: stage={d}\n", .{drive.index});
            }
            if (fork_escape and drive.index == 6) {
                if (!std.mem.eql(u8, keys, "/session\r") or drive.cursor > capture.items.len)
                    return error.InvalidWindowsForkEscapeFixture;
                // Nothing follows the lone Escape until the actual fresh
                // empty raw composer is independently observed on its
                // exclusive ConPTY, not just inferred from a text marker.
                const observer_deadline = if (drive.deadline.raw.nanoseconds < deadline.raw.nanoseconds) drive.deadline else deadline;
                if (proc.expired(ctx.io, observer_deadline)) return error.PtyStepTimeout;
                _ = try waitComposerObserver(ctx, console, output.read.?, &capture, observer_deadline, .mapped_thinking_empty, child.pid);
                if (proc.expired(ctx.io, drive.deadline) or proc.expired(ctx.io, deadline)) return error.PtyStepTimeout;
                std.debug.print("ConPTY fork lone Escape returned empty composer before later keys: cursor={d} captured={d}\n", .{ drive.cursor, capture.items.len });
            }
            if (mapped_thinking_runtime and drive.index == 10) {
                if (!driving.mappedThinkingMediumReady(drive, capture.items) or !std.mem.eql(u8, keys, "\x1b[18~"))
                    return error.FixtureMissingFreshMappedThinkingMedium;
                // The status is printed before the next composer owns input.
                // Verify the exact empty raw frame before sending original F7.
                const observer_deadline = if (drive.deadline.raw.nanoseconds < deadline.raw.nanoseconds) drive.deadline else deadline;
                if (proc.expired(ctx.io, observer_deadline)) return error.PtyStepTimeout;
                std.debug.print("ConPTY mapped thinking fresh medium: cursor={d} captured={d}\n", .{ drive.cursor, capture.items.len });
                _ = try waitComposerObserver(ctx, console, output.read.?, &capture, observer_deadline, .mapped_thinking_empty, child.pid);
                if (proc.expired(ctx.io, drive.deadline) or proc.expired(ctx.io, deadline)) return error.PtyStepTimeout;
                std.debug.print("ConPTY mapped thinking returned composer: cursor={d} captured={d}\n", .{ drive.cursor, capture.items.len });
            }
            if (proof) |type_of_proof| switch (drive.index) {
                1 => {
                    if (idle_axes_observed or !std.mem.eql(u8, keys, idle_unicode_keys))
                        return error.InvalidOwnedIdleComposerSequence;
                    try waitComposerFrame(ctx, console, output.read.?, &capture, deadline, &wire, composer_start, .wide, child.pid);
                    // Every operation in this block is output observation
                    // or resize control. The input pipe is not passed in.
                    try waitComposerResize(ctx, console, output.read.?, &capture, deadline, .{ .columns = 25, .rows = 30 });
                    if (type_of_proof == .repaint)
                        try waitComposerFrame(ctx, console, output.read.?, &capture, deadline, &wire, composer_start, .narrow, child.pid);
                    try waitComposerResize(ctx, console, output.read.?, &capture, deadline, .{ .columns = 25, .rows = 7 });
                    if (type_of_proof == .repaint)
                        try waitComposerFrame(ctx, console, output.read.?, &capture, deadline, &wire, composer_start, .short, child.pid);
                    idle_axes_observed = true;
                },
                3 => {
                    if (std.mem.indexOf(u8, capture.items[drive.cursor..], "^C") == null)
                        return error.InvalidOwnedIdleComposerSequence;
                    try waitComposerFrame(ctx, console, output.read.?, &capture, deadline, &wire, composer_start, .empty, child.pid);
                    cancelled_from = capture.items.len;
                },
                4 => {
                    try waitComposerFrame(ctx, console, output.read.?, &capture, deadline, &wire, composer_start, .empty, child.pid);
                    const after_cancel = capture.items[(cancelled_from orelse return error.InvalidOwnedIdleComposerSequence)..];
                    if (std.mem.indexOf(u8, after_cancel, "efghijklmnopqrstuvwx") != null or
                        std.mem.indexOf(u8, after_cancel, idle_unicode_receipt) != null)
                        return error.FixtureStaleDraftAfterCancellation;
                },
                else => {},
            };
            if (drive.takeResize()) |next| {
                const result = ResizePseudoConsole(console, .{ .x = @intCast(next.columns), .y = @intCast(next.rows) });
                if (result != 0) return error.PseudoConsoleResizeFailed;
                // Resize and keyboard input use different ConPTY channels.
                // The signal write is not a receipt that geometry has applied.
                if (drive.requiresWindowsResizeConfirmation()) probe = try beginViewportProbe(ctx, console, next);
            }
            if (try viewportAcknowledged(&probe)) {
                if (transcript_motion and drive.index == 11 and
                    (proc.expired(ctx.io, drive.deadline) or proc.expired(ctx.io, deadline))) return error.PtyStepTimeout;
                if (mapped_thinking_runtime and drive.index == 10 and
                    (proc.expired(ctx.io, drive.deadline) or proc.expired(ctx.io, deadline))) return error.PtyStepTimeout;
                const summary_split = if (summary_keys) driving.ownedTreeSummaryKeysSplit(options, drive.index) else null;
                const ascii_split = if (proof == null) driving.treeAsciiSplit(options, drive.index) else null;
                const count = if (fork_escape and drive.index == 1) split_fork: {
                    if (!std.mem.eql(u8, keys, "\x1b[A") or drive.offset != 0)
                        return error.InvalidWindowsForkEscapeFixture;
                    const cursor = capture.items.len;
                    // The private transport gets an incomplete CSI prefix
                    // alone for longer than either admitted Escape timeout.
                    // Do not infer the host's internal console read boundary.
                    const first = try writeComposerKeys(input.write.?, keys[0..2]);
                    if (first != 2) return error.InvalidWindowsForkEscapeFixture;
                    const started = Io.Timestamp.now(ctx.io, .awake).toMilliseconds();
                    const held = proc.now(ctx.io, 75);
                    while (!proc.expired(ctx.io, held)) {
                        _ = try drain(ctx, output.read.?, &capture, false);
                        if (std.mem.indexOf(u8, capture.items[cursor..], "session entries") != null or
                            std.mem.indexOf(u8, capture.items[cursor..], "[1/2] Filter:") != null or
                            std.mem.indexOf(u8, capture.items[cursor..], "Forked. Edit the literal draft") != null)
                            return error.FixtureIncompleteForkSequenceChangedView;
                        try Io.sleep(ctx.io, .fromMilliseconds(2), .awake);
                    }
                    if (WaitForSingleObject(child.process, 0) != wait_timeout or
                        proc.expired(ctx.io, drive.deadline) or proc.expired(ctx.io, deadline))
                        return error.PtyStepTimeout;
                    const elapsed = Io.Timestamp.now(ctx.io, .awake).toMilliseconds() - started;
                    if (elapsed < 75) return error.FixtureIncompleteForkSequenceChangedView;
                    const second = try writeComposerKeys(input.write.?, keys[2..]);
                    if (second != 1) return error.InvalidWindowsForkEscapeFixture;
                    std.debug.print("ConPTY fork split CSI prefix held {d}ms before remainder\n", .{elapsed});
                    break :split_fork first + second;
                } else if ((tree_escape and drive.index == 1) or (label_escape and drive.index == driving.owned_tree_label_split_stage) or summary_split != null or ascii_split != null) split_tree: {
                    const expected_keys: []const u8 = if (ascii_split) |split| split.keys else if (summary_split) |split| split.keys else if (label_escape) driving.owned_tree_label_split_keys else "\x1b[A";
                    const forbidden_frame: []const u8 = if (ascii_split) |split| split.forbidden_frame else if (summary_split) |split| split.forbidden_frame else if (label_escape) driving.owned_tree_label_escape_focus else "[3/4] default Filter:";
                    if (!std.mem.eql(u8, keys, expected_keys) or drive.offset != 0)
                        return error.InvalidOwnedTreeEscapeFixture;
                    const cursor = capture.items.len;
                    if (try writeComposerKeys(input.write.?, keys[0..2]) != 2)
                        return error.InvalidOwnedTreeEscapeFixture;
                    const started = Io.Timestamp.now(ctx.io, .awake).toMilliseconds();
                    const held = proc.now(ctx.io, 75);
                    while (!proc.expired(ctx.io, held)) {
                        _ = try drain(ctx, output.read.?, &capture, false);
                        if (std.mem.indexOf(u8, capture.items[cursor..], "session entries") != null or
                            std.mem.indexOf(u8, capture.items[cursor..], forbidden_frame) != null or
                            (label_escape and std.mem.indexOf(u8, capture.items[cursor..], "Label saved.") != null) or
                            (summary_split != null and (std.mem.indexOf(u8, capture.items[cursor..], "Select branch tip") != null or std.mem.indexOf(u8, capture.items[cursor..], "Branch summary saved.") != null)) or
                            std.mem.indexOf(u8, capture.items[cursor..], "Branch selected") != null)
                            return error.FixtureIncompleteTreeSequenceChangedView;
                        try Io.sleep(ctx.io, .fromMilliseconds(2), .awake);
                    }
                    if (WaitForSingleObject(child.process, 0) != wait_timeout or
                        proc.expired(ctx.io, drive.deadline) or proc.expired(ctx.io, deadline))
                        return error.PtyStepTimeout;
                    const elapsed = Io.Timestamp.now(ctx.io, .awake).toMilliseconds() - started;
                    if (elapsed < 75) return error.FixtureIncompleteTreeSequenceChangedView;
                    const suffix = try writeComposerKeys(input.write.?, keys[2..]);
                    if (suffix != keys.len - 2) return error.InvalidOwnedTreeEscapeFixture;
                    if (ascii_split != null) {
                        std.debug.print("ConPTY owned tree ASCII CSI-u prefix held {d}ms before remainder\n", .{elapsed});
                    } else if (summary_split != null) {
                        std.debug.print("ConPTY owned tree summary split CSI prefix held {d}ms before remainder\n", .{elapsed});
                    } else if (label_escape) std.debug.print("ConPTY owned tree label split CSI prefix held {d}ms before remainder\n", .{elapsed}) else std.debug.print("ConPTY tree split CSI prefix held {d}ms before remainder\n", .{elapsed});
                    break :split_tree 2 + suffix;
                } else if (proof != null and drive.index == 1) split: {
                    // Two real host writes, not a claim about whether the
                    // console host returns two UTF-16 reads to the app.
                    const first = try writeComposerKeys(input.write.?, keys[0..idle_split_at]);
                    const second = try writeComposerKeys(input.write.?, keys[idle_split_at..]);
                    break :split first + second;
                } else try writeComposerKeys(input.write.?, keys);
                try drive.written(ctx.io, count, capture.items.len);
            }
        }
        switch (WaitForSingleObject(child.process, 0)) {
            wait_object => {
                exited = true;
                if (probe != null) return error.PseudoConsoleResizeNotAcknowledged;
                if (!drive.complete()) return error.PseudoConsoleExitedBeforeInput;
                var code: u32 = 0;
                if (GetExitCodeProcess(child.process, &code) == 0) return error.PseudoConsoleStatusFailed;
                if (initial_mode) |saved| {
                    if (!idle_axes_observed or cancelled_from == null or code != 0)
                        return error.InvalidOwnedIdleComposerSequence;
                    // The post-exit observer's attachment and ConPTY teardown
                    // cannot supply the first outgoing restoration receipt.
                    try waitComposerWire(ctx, output.read.?, &capture, deadline, &wire, false, drive.cursor);
                    const restored = try waitComposerObserver(ctx, console, output.read.?, &capture, deadline, .mode, 0);
                    if (restored != saved) return error.FixtureOwnedComposerModeNotRestored;
                    try waitComposerWire(ctx, output.read.?, &capture, deadline, &wire, false, drive.cursor);
                }
                drop(&input.write);
                needs_close = false;
                try closeAndDrainWithEof(ctx, console, &output.read, &capture, true, initial_mode != null);
                if (initial_mode != null) {
                    if (!(try wire.scan(capture.items)) or !wire.matches(false, drive.cursor))
                        return error.FixtureComposerWireNotRestored;
                    std.debug.print("ConPTY composer: input/output modes restored; outgoing cursor shown, paste and alternate off through EOF\n", .{});
                }
                const term: std.process.Child.Term = if (code <= 255) .{ .exited = @intCast(code) } else .{ .unknown = code };
                return .{ .output = capture.items, .term = term };
            },
            wait_timeout => {},
            else => return error.PseudoConsoleWaitFailed,
        }
        if (!chunk) try Io.sleep(ctx.io, .fromMilliseconds(2), .awake);
    }
    if (probe != null) return error.PseudoConsoleResizeNotAcknowledged;
    return error.PseudoConsoleFixtureTimedOut;
}

const output_only_receipt: u32 = 0x4350_4f03;
const fixture_keyboard = [_]InputRecord{
    .{ .kind = 1, .event = .{ .key = .{ .down = 1, .repeats = 1, .virtual_key = 'Q', .scan_code = 0, .unicode_char = 'q', .controls = 0 } } },
    .{ .kind = 1, .event = .{ .key = .{ .down = 1, .repeats = 1, .virtual_key = 0x0d, .scan_code = 0, .unicode_char = '\r', .controls = 0 } } },
};

fn actualConsoleMode(handle: H) !u32 {
    var mode: u32 = 0;
    if (GetConsoleMode(handle, &mode) == 0) return error.FixtureExpectedConsoleInput;
    return mode;
}

fn expectUntouchedConsole(input: H, original_mode: u32) !void {
    if (try actualConsoleMode(input) != original_mode) return error.FixturePiChangedConsoleInputMode;
    var pending: [32]InputRecord = undefined;
    var count: u32 = 0;
    if (PeekConsoleInputW(input, &pending, pending.len, &count) == 0 or count > pending.len)
        return error.FixtureCannotInspectOwnedConsoleInput;
    var found: usize = 0;
    for (pending[0..count]) |row| {
        if (row.kind != 1 or row.event.key.down == 0) continue;
        if (found == fixture_keyboard.len or !std.meta.eql(fixture_keyboard[found].event.key, row.event.key))
            return error.FixtureConsoleInputWasChanged;
        found += 1;
    }
    if (found != fixture_keyboard.len) return error.FixtureConsoleInputWasConsumed;
}

/// This entry is launched only by the fixture in a fresh owned ConPTY. It
/// passes that console's stdin unchanged to Pi, while stdout and stderr are
/// separately captured pipes. No keyboard input from the host is accessible.
pub fn observeRedirectedOutput(init: std.process.Init, binary: []const u8, work: []const u8, mock: []const u8) !void {
    const a = init.arena.allocator();
    const io = init.io;
    if (!std.fs.path.isAbsolute(binary) or !std.mem.eql(u8, std.fs.path.basename(binary), "pi.exe") or
        !std.fs.path.isAbsolute(work) or !std.fs.path.isAbsolute(mock) or !std.mem.eql(u8, std.fs.path.dirname(mock) orelse "", work) or
        !std.mem.eql(u8, std.fs.path.basename(mock), "answers.json"))
        return error.ExpectedPrivateRedirectedFixture;
    if (!(try Io.File.stdin().isTty(io))) return error.FixtureExpectedConsoleInput;
    const input = GetStdHandle(stdin_id) orelse return error.FixtureExpectedConsoleInput;
    var console_clients: [2]u32 = undefined;
    if (GetConsoleProcessList(&console_clients, console_clients.len) != 1 or console_clients[0] != GetCurrentProcessId())
        return error.FixtureExpectedAnExclusiveOwnedConsole;
    const original_mode = try actualConsoleMode(input);
    _ = try actualConsoleMode(GetStdHandle(out_id) orelse return error.FixtureExpectedConsoleInput);
    var inserted: u32 = 0;
    if (WriteConsoleInputW(input, &fixture_keyboard, fixture_keyboard.len, &inserted) == 0 or inserted != fixture_keyboard.len)
        return error.FixtureCannotQueueOwnedConsoleInput;
    try expectUntouchedConsole(input, original_mode);

    const common = &[_][]const u8{ binary, "--offline", "--mock-script", mock, "--no-session" };
    for ([_]struct { []const []const u8, bool }{
        .{ &.{"prompt"}, true },
        .{ &.{ "--mode", "text", "prompt" }, true },
        .{ &.{}, false },
    }) |scenario| {
        const result = try proc.collect(a, io, .{
            .argv = try std.mem.concat(a, []const u8, &.{ common, scenario[0] }),
            .cwd = work,
            .environ = init.environ_map,
            .stdin = .inherit,
            .create_no_window = false, // Inherit the private ConPTY, not a new or detached console.
            .each_limit = 16 * 1024,
            .timeout_ms = 6000,
        });
        try std.testing.expect(result.term == .exited);
        if (scenario[1]) {
            try std.testing.expectEqual(@as(u8, 0), result.term.exited);
            try std.testing.expectEqualStrings("only the answer\n", result.stdout);
            try std.testing.expectEqualStrings("", result.stderr);
        } else {
            try std.testing.expect(result.term.exited != 0);
            try std.testing.expectEqualStrings("", result.stdout);
            try Case.contains(result.stderr, "ExpectedPrompt");
        }
        try expectUntouchedConsole(input, original_mode);
    }
    ExitProcess(output_only_receipt);
}

pub fn testRedirectedOutput(ctx: *Case) !void {
    try ctx.env.put("TERM", "xterm-256color");
    try ctx.answers(&.{"only the answer"});
    var box_input = try Pipe.create();
    defer box_input.close();
    var box_output = try Pipe.create();
    defer box_output.close();
    var console: H = undefined;
    if (CreatePseudoConsole(.{ .x = 100, .y = 30 }, box_input.read.?, box_output.write.?, 0, &console) != 0)
        return error.CreatePseudoConsoleFailed;
    drop(&box_input.read);
    drop(&box_output.write);
    var needs_close = true;
    var capture: std.ArrayList(u8) = .empty;
    defer if (needs_close) {
        drop(&box_input.write);
        closeAndDrain(ctx, console, &box_output.read, &capture, false) catch {};
    };
    const child = try launchInConsole(ctx, console, &.{
        ctx.runner, "--fixture-conpty-output-only", ctx.binary, ctx.root, try ctx.path("answers.json"),
    });
    defer _ = CloseHandle(child.thread);
    defer _ = CloseHandle(child.process);
    var ended = false;
    defer if (!ended) {
        _ = TerminateProcess(child.process, 125);
        _ = WaitForSingleObject(child.process, 5000);
    };
    const deadline = proc.now(ctx.io, 20_000);
    while (!proc.expired(ctx.io, deadline)) {
        const chunk = try drain(ctx, box_output.read.?, &capture, false);
        switch (WaitForSingleObject(child.process, 0)) {
            wait_object => {
                ended = true;
                var code: u32 = 0;
                if (GetExitCodeProcess(child.process, &code) == 0) return error.PseudoConsoleStatusFailed;
                drop(&box_input.write);
                needs_close = false;
                try closeAndDrain(ctx, console, &box_output.read, &capture, true);
                if (code != output_only_receipt) {
                    var log: [4096]u8 = undefined;
                    std.debug.print("Owned redirected ConPTY exited {d}: {s}\n", .{
                        code, Case.escapeExcerpt(capture.items[capture.items.len -| 1024..], &log),
                    });
                    return error.FixtureRedirectedConsoleProofDidNotFinish;
                }
                std.debug.print("ConPTY redirected stdout: three scenarios, original input and mode retained\n", .{});
                return;
            },
            wait_timeout => {},
            else => return error.PseudoConsoleWaitFailed,
        }
        if (!chunk) try Io.sleep(ctx.io, .fromMilliseconds(2), .awake);
    }
    return error.FixtureRedirectedConsoleTimedOut;
}

/// Exercise the same already-broken stdout relation as the legacy fixture.
pub fn observeBrokenStdout(ctx: *Case, args: []const []const u8) !struct { term: std.process.Child.Term, stderr: []const u8 } {
    if (args.len == 0 or !Case.eql(args[0], ctx.binary)) return error.ExpectedFixtureBinary;
    var input = try Pipe.create();
    defer input.close();
    var output = try Pipe.create();
    defer output.close();
    var errors = try Pipe.create();
    defer errors.close();
    drop(&input.write);
    drop(&output.read);
    // The ProcThread attribute restricts inheritance to these three owned
    // handles, and does not alter the user's or test runner's own std handles.
    var inherit = [_]H{ input.read.?, output.write.?, errors.write.? };
    for (inherit) |handle| if (SetHandleInformation(handle, 1, 1) == 0) return error.FixtureHandleSetup;
    var attribute_size: usize = 0;
    _ = InitializeProcThreadAttributeList(null, 1, 0, &attribute_size);
    if (attribute_size == 0 or attribute_size > 4096) return error.FixtureAttributeSize;
    const storage = try ctx.a.alignedAlloc(u8, .of(usize), attribute_size);
    if (InitializeProcThreadAttributeList(storage.ptr, 1, 0, &attribute_size) == 0) return error.FixtureAttributeInit;
    defer DeleteProcThreadAttributeList(storage.ptr);
    if (UpdateProcThreadAttribute(storage.ptr, 0, 0x00020002, &inherit, @sizeOf(@TypeOf(inherit)), null, null) == 0)
        return error.FixtureAttributeSet;
    const startup: StartupEx = .{
        .startup = .{
            .cb = @sizeOf(StartupEx),
            .flags = 0x00000100, // STARTF_USESTDHANDLES
            .stdin = inherit[0],
            .stdout = inherit[1],
            .stderr = inherit[2],
        },
        .attrs = storage.ptr,
    };
    const exe = try std.unicode.utf8ToUtf16LeAllocZ(ctx.a, ctx.binary);
    const line = try commandLine(ctx, args);
    const cwd = try std.unicode.utf8ToUtf16LeAllocZ(ctx.a, ctx.root);
    const env = try environmentBlock(ctx);
    const create_no_window = 0x08000000;
    var info: ProcInfo = undefined;
    if (CreateProcessW(exe, line, null, null, 1, startup_extended | environment_unicode | create_no_window, env.ptr, cwd, &startup.startup, &info) == 0) {
        std.debug.print("owned stderr capture launch failed: Windows error {d}\n", .{GetLastError()});
        return error.BrokenPipeProcessFailed;
    }
    defer _ = CloseHandle(info.thread);
    defer _ = CloseHandle(info.process);
    var exited = false;
    defer if (!exited) {
        _ = TerminateProcess(info.process, 125);
        _ = WaitForSingleObject(info.process, 2000);
    };
    drop(&errors.write);
    drop(&input.read);
    drop(&output.write);
    var stderr: std.ArrayList(u8) = .empty;
    const deadline = proc.now(ctx.io, 10_000);
    while (!proc.expired(ctx.io, deadline)) {
        const read_any = try drain(ctx, errors.read.?, &stderr, false);
        if (stderr.items.len > 64 * 1024) return error.BrokenPipeDiagnosticLimit;
        switch (WaitForSingleObject(info.process, 0)) {
            wait_object => {
                exited = true;
                var code: u32 = 0;
                if (GetExitCodeProcess(info.process, &code) == 0) return error.BrokenPipeFixtureStatus;
                while (try drain(ctx, errors.read.?, &stderr, false)) {
                    if (proc.expired(ctx.io, deadline) or stderr.items.len > 64 * 1024)
                        return error.BrokenPipeDiagnosticLimit;
                }
                const term: std.process.Child.Term = if (code <= 255) .{ .exited = @intCast(code) } else .{ .unknown = code };
                return .{ .term = term, .stderr = stderr.items };
            },
            wait_timeout => {},
            else => return error.BrokenPipeFixtureWait,
        }
        if (!read_any) try Io.sleep(ctx.io, .fromMilliseconds(2), .awake);
    }
    return error.BrokenPipeFixtureTimedOut;
}
