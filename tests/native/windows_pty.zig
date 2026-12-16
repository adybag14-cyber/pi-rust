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
extern "kernel32" fn SetStdHandle(handle: u32, value: ?H) callconv(.winapi) i32;
extern "kernel32" fn SetHandleInformation(handle: H, mask: u32, flags: u32) callconv(.winapi) i32;
extern "kernel32" fn CloseHandle(handle: H) callconv(.winapi) i32;
extern "kernel32" fn PeekNamedPipe(pipe: H, buffer: ?*anyopaque, size: u32, read: ?*u32, remaining: ?*u32, message: ?*u32) callconv(.winapi) i32;
extern "kernel32" fn ReadFile(file: H, bytes: [*]u8, len: u32, read: *u32, overlapped: ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn WriteFile(file: H, bytes: [*]const u8, len: u32, sent: *u32, overlapped: ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;

const MixedKey = extern struct {
    down: i32,
    repeat: u16,
    vk: u16,
    scan: u16,
    scalar: u16,
    controls: u32,
};
const MixedRecord = extern struct { kind: u16, key: MixedKey };
comptime {
    if (@sizeOf(MixedRecord) != 20 or @offsetOf(MixedRecord, "key") != 4) @compileError("Unexpected Windows INPUT_RECORD ABI");
}
extern "kernel32" fn GetConsoleMode(handle: H, mode: *u32) callconv(.winapi) i32;
extern "kernel32" fn GetFileType(handle: H) callconv(.winapi) u32;
extern "kernel32" fn GetCurrentProcess() callconv(.winapi) H;
extern "kernel32" fn DuplicateHandle(src: H, handle: H, dst: H, copy: *H, access: u32, inherit: i32, flags: u32) callconv(.winapi) i32;
extern "kernel32" fn WriteConsoleInputW(handle: H, records: [*]const MixedRecord, n: u32, done: *u32) callconv(.winapi) i32;
extern "kernel32" fn PeekConsoleInputW(handle: H, records: [*]MixedRecord, n: u32, done: *u32) callconv(.winapi) i32;

const mixed_fixture_marker = "owned-mixed-stdio-fixture";
const mixed_fixture_witness = "Pi native tests: private ConPTY only\n";
const mixed_driver_flag = "--fixture-windows-mixed-stdio";
const mixed_attest_flag = "--fixture-windows-attest-handles";
const mixed_attest_line = "verified tty-input pipe-output\n";
const mixed_complete_line = "verified mixed console output and unchanged input";
const mixed_poison: MixedRecord = .{
    .kind = 1,
    .key = .{ .down = 1, .repeat = 1, .vk = 0x5a, .scan = 0, .scalar = 'z', .controls = 0 },
};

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
    if (options.fixture_url) |url| {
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

    return launchConsoleArgs(ctx, console, ctx.binary, args.items);
}

fn launchConsoleArgs(ctx: *const Case, console: H, binary: []const u8, args: []const []const u8) !ProcInfo {
    const command = try commandLine(ctx, args);
    const executable = try std.unicode.utf8ToUtf16LeAllocZ(ctx.a, binary);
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

fn drain(ctx: *const Case, pipe: H, output: *std.ArrayList(u8), discard: bool) !bool {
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
        if (!chunk and task.done.load(.acquire)) return;
        if (!chunk) try Io.sleep(ctx.io, .fromMilliseconds(2), .awake);
    }
    return error.PseudoConsoleTailTimeout;
}

const ConsoleResult = struct { output: []const u8, term: std.process.Child.Term };

pub fn run(ctx: *Case, options: Options) !ConsoleResult {
    return runConsole(ctx, options, false);
}

fn runConsole(ctx: *Case, options: Options, mixed: bool) !ConsoleResult {
    var drive: ?driving.Drive = if (mixed) null else try driving.Drive.init(ctx.io, options);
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

    const child = if (mixed)
        try launchConsoleArgs(ctx, console, ctx.runner, &.{ ctx.runner, mixed_driver_flag, ctx.binary })
    else
        try launch(ctx, console, options);
    defer _ = CloseHandle(child.thread);
    defer _ = CloseHandle(child.process);
    var exited = false;
    defer if (!exited) {
        _ = TerminateProcess(child.process, 125);
        _ = WaitForSingleObject(child.process, 5000);
    };
    const deadline = proc.now(ctx.io, options.timeout_ms);
    while (!proc.expired(ctx.io, deadline)) {
        const chunk = try drain(ctx, output.read.?, &capture, false);
        if (drive) |*driver| {
            if (try driver.next(ctx.io, capture.items, true, true)) |keys| {
                if (driver.takeResize()) |next| {
                    const result = ResizePseudoConsole(console, .{ .x = @intCast(next.columns), .y = @intCast(next.rows) });
                    if (result != 0) return error.PseudoConsoleResizeFailed;
                }
                var count: u32 = 0;
                if (WriteFile(input.write.?, keys.ptr, @intCast(keys.len), &count, null) == 0 or count != keys.len)
                    return error.PseudoConsoleWriteFailed;
                try driver.written(ctx.io, count, capture.items.len);
            }
        }
        switch (WaitForSingleObject(child.process, 0)) {
            wait_object => {
                exited = true;
                if (drive) |driver| if (!driver.complete()) return error.PseudoConsoleExitedBeforeInput;
                var code: u32 = 0;
                if (GetExitCodeProcess(child.process, &code) == 0) return error.PseudoConsoleStatusFailed;
                drop(&input.write);
                needs_close = false;
                try closeAndDrain(ctx, console, &output.read, &capture, true);
                const term: std.process.Child.Term = if (code <= 255) .{ .exited = @intCast(code) } else .{ .unknown = code };
                return .{ .output = capture.items, .term = term };
            },
            wait_timeout => {},
            else => return error.PseudoConsoleWaitFailed,
        }
        if (!chunk) try Io.sleep(ctx.io, .fromMilliseconds(2), .awake);
    }
    return error.PseudoConsoleFixtureTimedOut;
}

/// Used by the private integration binary only; never linked into Pi.
pub fn attestMixedFixture(io: Io) !void {
    const input = GetStdHandle(stdin_id) orelse return error.ExpectedFixtureInput;
    const output = GetStdHandle(out_id) orelse return error.ExpectedFixtureOutput;
    const err = GetStdHandle(err_id) orelse return error.ExpectedFixtureOutput;
    var mode: u32 = 0;
    if (GetConsoleMode(input, &mode) == 0 or GetConsoleMode(output, &mode) != 0 or GetConsoleMode(err, &mode) != 0 or
        GetFileType(output) != 3 or GetFileType(err) != 3) return error.UnprovenMixedFixture;
    try Io.File.stdout().writeStreamingAll(io, mixed_attest_line);
}

fn fixtureConsoleMode(h: H) !u32 {
    var mode: u32 = 0;
    if (GetConsoleMode(h, &mode) == 0) return error.ExpectedFixtureConsole;
    return mode;
}

fn checkFixtureInput(h: H, initial: u32) !void {
    if (try fixtureConsoleMode(h) != initial) return error.FixtureConsoleModeChanged;
    var records: [32]MixedRecord = undefined;
    var count: u32 = 0;
    if (PeekConsoleInputW(h, &records, records.len, &count) == 0 or count > records.len)
        return error.FixtureConsolePeekFailed;
    for (records[0..count]) |r| {
        if (r.kind == mixed_poison.kind and r.key.down == 1 and r.key.scalar == mixed_poison.key.scalar and r.key.vk == mixed_poison.key.vk) return;
    }
    return error.FixtureInputWasConsumed;
}

const MixedCapture = struct { status: u32, stdout: []const u8, stderr: []const u8 };

fn collectMixed(ctx: *const Case, input: H, args: []const []const u8) !MixedCapture {
    if (args.len == 0 or !(Case.eql(args[0], ctx.runner) or Case.eql(args[0], ctx.binary))) return error.UnexpectedFixtureBinary;
    var output = try Pipe.create();
    defer output.close();
    var errors = try Pipe.create();
    defer errors.close();

    const current = GetCurrentProcess();
    var stdin_copy: H = undefined;
    // Duplicate only the private pseudoconsole input into this same process.
    if (DuplicateHandle(current, input, current, &stdin_copy, 0, 1, 2) == 0) return error.FixtureConsoleDuplicateFailed;
    defer _ = CloseHandle(stdin_copy);
    _ = try fixtureConsoleMode(stdin_copy);
    var inherit = [_]H{ stdin_copy, output.write.?, errors.write.? };
    for (inherit[1..]) |h| if (SetHandleInformation(h, 1, 1) == 0) return error.FixtureHandleSetup;

    var size: usize = 0;
    _ = InitializeProcThreadAttributeList(null, 1, 0, &size);
    if (size == 0 or size > 4096) return error.FixtureAttributeSize;
    const mem = try ctx.a.alignedAlloc(u8, .of(usize), size);
    if (InitializeProcThreadAttributeList(mem.ptr, 1, 0, &size) == 0) return error.FixtureAttributeInit;
    defer DeleteProcThreadAttributeList(mem.ptr);
    if (UpdateProcThreadAttribute(mem.ptr, 0, 0x00020002, &inherit, @sizeOf(@TypeOf(inherit)), null, null) == 0)
        return error.FixtureAttributeSet;
    const startup: StartupEx = .{
        .startup = .{ .cb = @sizeOf(StartupEx), .flags = 0x100, .stdin = inherit[0], .stdout = inherit[1], .stderr = inherit[2] },
        .attrs = mem.ptr,
    };
    const exe = try std.unicode.utf8ToUtf16LeAllocZ(ctx.a, args[0]);
    const line = try commandLine(ctx, args);
    const cwd = try std.unicode.utf8ToUtf16LeAllocZ(ctx.a, ctx.root);
    const env = try environmentBlock(ctx);
    var child: ProcInfo = undefined;
    // Do not detach or create another terminal. The child shares only this
    // previously-created fixture console while stdout and stderr are pipes.
    if (CreateProcessW(exe, line, null, null, 1, startup_extended | environment_unicode, env.ptr, cwd, &startup.startup, &child) == 0)
        return error.FixtureMixedCreateFailed;
    defer _ = CloseHandle(child.thread);
    defer _ = CloseHandle(child.process);
    var exited = false;
    defer if (!exited) {
        _ = TerminateProcess(child.process, 125);
        _ = WaitForSingleObject(child.process, 2000);
    };
    drop(&output.write);
    drop(&errors.write);
    var stdout: std.ArrayList(u8) = .empty;
    var stderr: std.ArrayList(u8) = .empty;
    const deadline = proc.now(ctx.io, 2300);
    while (!proc.expired(ctx.io, deadline)) {
        const a = drain(ctx, output.read.?, &stdout, false) catch return error.FixtureMixedCaptureFailed;
        const b = drain(ctx, errors.read.?, &stderr, false) catch return error.FixtureMixedCaptureFailed;
        if (stdout.items.len > 16 * 1024 or stderr.items.len > 16 * 1024) return error.FixtureMixedOutputLimit;
        switch (WaitForSingleObject(child.process, 0)) {
            wait_object => {
                exited = true;
                var status: u32 = 0;
                if (GetExitCodeProcess(child.process, &status) == 0) return error.FixtureMixedStatus;
                while (true) {
                    const x = try drain(ctx, output.read.?, &stdout, false);
                    const y = try drain(ctx, errors.read.?, &stderr, false);
                    if (proc.expired(ctx.io, deadline) or stdout.items.len > 16 * 1024 or stderr.items.len > 16 * 1024)
                        return error.FixtureMixedOutputLimit;
                    if (!x and !y) break;
                }
                return .{ .status = status, .stdout = stdout.items, .stderr = stderr.items };
            },
            wait_timeout => {},
            else => return error.FixtureMixedWait,
        }
        if (!a and !b) try Io.sleep(ctx.io, .fromMilliseconds(2), .awake);
    }
    return error.FixtureMixedTimeout;
}

pub fn runMixedFixture(init: std.process.Init, raw: []const []const u8) !void {
    if (raw.len != 3 or !Case.eql(raw[1], mixed_driver_flag)) return error.MixedFixtureOnly;
    const a = init.arena.allocator();
    const io = init.io;
    const dir = Io.Dir.cwd();
    const root = try dir.realPathFileAlloc(io, ".", a);
    const home = try dir.realPathFileAlloc(io, init.environ_map.get("HOME") orelse return error.MixedFixtureOnly, a);
    const binary = try dir.realPathFileAlloc(io, raw[2], a);
    const runner = try dir.realPathFileAlloc(io, raw[0], a);
    if (!std.ascii.eqlIgnoreCase(root, home) or !std.ascii.eqlIgnoreCase(std.fs.path.basename(binary), "pi.exe") or
        !std.ascii.eqlIgnoreCase(std.fs.path.basename(runner), "pi-native-cli-tests.exe")) return error.MixedFixtureOnly;
    const ctx: Case = .{ .a = a, .io = io, .root = root, .dir = dir, .binary = binary, .runner = runner, .env = init.environ_map.* };
    if (!Case.eql(try ctx.read(mixed_fixture_marker), mixed_fixture_witness)) return error.MixedFixtureOnly;
    const input = GetStdHandle(stdin_id) orelse return error.ExpectedFixtureInput;
    const initial = try fixtureConsoleMode(input);
    var count: u32 = 0;
    const records = [_]MixedRecord{mixed_poison};
    if (WriteConsoleInputW(input, &records, 1, &count) == 0 or count != 1)
        return error.FixtureConsoleInputFailed;
    try checkFixtureInput(input, initial);
    const attest = try collectMixed(&ctx, input, &.{ runner, mixed_attest_flag });
    if (attest.status != 0 or !Case.eql(attest.stdout, mixed_attest_line) or attest.stderr.len != 0)
        return error.UnprovenMixedFixture;
    try checkFixtureInput(input, initial);

    const common = &[_][]const u8{ binary, "--offline", "--mock-script", try ctx.path("answers.json"), "--no-session" };
    for ([_]struct { []const []const u8, bool }{
        .{ &.{"prompt"}, true },
        .{ &.{ "--mode", "text", "prompt" }, true },
        .{ &.{}, false },
    }) |row| {
        const args = try std.mem.concat(a, []const u8, &.{ common, row[0] });
        const result = try collectMixed(&ctx, input, args);
        if (row[1]) {
            if (result.status != 0 or !Case.eql(result.stdout, "only the answer\n") or result.stderr.len != 0)
                return error.MismatchedFixtureAnswer;
        } else {
            if (result.status == 0 or result.stdout.len != 0) return error.UnexpectedFixturePromptFallback;
            try Case.contains(result.stderr, "ExpectedPrompt");
        }
        try checkFixtureInput(input, initial);
    }
    try Io.File.stdout().writeStreamingAll(io, mixed_complete_line ++ "\n");
}

pub fn testRedirectedOutput(ctx: *Case) !void {
    try ctx.write(mixed_fixture_marker, mixed_fixture_witness);
    try ctx.answers(&.{"only the answer"});
    const report = try runConsole(ctx, .{ .timeout_ms = 14_000 }, true);
    if (report.term != .exited or report.term.exited != 0) {
        std.debug.print("mixed stdio fixture result: {s}\n", .{report.output});
        return error.MixedFixtureExited;
    }
    try Case.contains(report.output, mixed_complete_line);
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
