//! Scripted, in-memory terminal key sequencing for local test fixtures.
const std = @import("std");
const proc = @import("process.zig");
const Io = std.Io;

pub const Condition = union(enum) { initial, prompt, saw: []const u8 };
pub const Size = struct { columns: u16, rows: u16 };
pub const Stage = struct {
    wait_for: Condition = .initial,
    keys: []const u8,
    release: ?*std.atomic.Value(bool) = null,
    resize: ?Size = null,
    confirm_windows_resize: bool = false,
};

pub const Options = struct {
    keys: []const u8 = "",
    stages: []const Stage = &.{},
    resume_mode: bool = false,
    force_stream: bool = false,
    fixture_url: ?[]const u8 = null,
    session: []const u8 = "windows.jsonl",
    no_session: bool = false,
    flags: []const []const u8 = &.{},
    timeout_ms: i64 = 8000,
    stage_timeout_ms: i64 = 5000,
    report_timeout_state: bool = false,
};

pub const Drive = struct {
    options: Options,
    index: usize = 0,
    offset: usize = 0,
    cursor: usize = 0,
    started: bool = false,
    resized: bool = false,
    deadline: Io.Clock.Timestamp,

    pub fn init(io: Io, options: Options) !Drive {
        if (options.keys.len > 4096 or (options.keys.len != 0 and options.stages.len != 0))
            return error.UnboundedConsoleInput;
        if (options.keys.len == 0 and options.stages.len == 0) return error.EmptyTerminalFixture;
        if (options.stages.len > 32) return error.UnboundedConsoleInput;
        for (options.stages) |stage| {
            if (stage.keys.len == 0 or stage.keys.len > 4096) return error.UnboundedConsoleInput;
            if (stage.confirm_windows_resize and stage.resize == null) return error.MissingConsoleSizeConfirmationTarget;
            if (stage.resize) |s| if (s.columns == 0 or s.columns > 200 or s.rows == 0 or s.rows > 80) return error.UnboundedConsoleSize;
        }
        return .{ .options = options, .deadline = proc.now(io, options.timeout_ms) };
    }

    pub fn complete(self: Drive) bool {
        return self.index >= if (self.options.stages.len != 0) self.options.stages.len else 1;
    }

    fn current(self: Drive) Stage {
        return if (self.options.stages.len != 0) self.options.stages[self.index] else .{ .keys = self.options.keys };
    }

    pub fn next(self: *Drive, io: Io, output: []const u8, raw: bool, windows: bool) !?[]const u8 {
        if (self.complete()) return null;
        if (proc.expired(io, self.deadline)) {
            if (self.options.report_timeout_state) std.debug.print(
                "PtyStepTimeout state: stage={d} cursor={d} captured={d} started={d} resized={d} offset={d}\n",
                .{ self.index, self.cursor, output.len, @intFromBool(self.started), @intFromBool(self.resized), self.offset },
            );
            return error.PtyStepTimeout;
        }
        const stage = self.current();
        if (self.started) return stage.keys[self.offset..];
        const view = output[self.cursor..];
        const ready = switch (stage.wait_for) {
            .initial, .prompt => blk: {
                if (!raw) break :blk false;
                if (stage.wait_for == .initial and self.options.resume_mode)
                    break :blk std.mem.indexOf(u8, view, "Filter:") != null;
                if (std.mem.indexOf(u8, view, "session entries") == null) break :blk false;
                // Truecolor wraps the rendered prompt in start and reset SGR.
                // Wait for the complete prompt, not just a marker earlier in
                // the status screen or an incomplete escape sequence.
                break :blk if (windows)
                    std.mem.indexOfScalar(u8, view, '>') != null
                else
                    std.mem.endsWith(u8, view, "> ") or std.mem.endsWith(u8, view, "> \x1b[0m");
            },
            .saw => |pattern| std.mem.indexOf(u8, view, pattern) != null,
        };
        if (!ready) return null;
        self.started = true;
        if (stage.release) |gate| gate.store(true, .release);
        return stage.keys;
    }

    /// The per-OS driver applies a size at most once just before writing
    /// the first keyboard bytes for that stage, even after a partial write.
    pub fn takeResize(self: *Drive) ?Size {
        if (!self.started or self.resized or self.complete()) return null;
        self.resized = true;
        return self.current().resize;
    }

    pub fn requiresWindowsResizeConfirmation(self: Drive) bool {
        return !self.complete() and self.current().confirm_windows_resize;
    }

    pub fn written(self: *Drive, io: Io, sent: usize, cursor: usize) !void {
        if (self.complete() or !self.started) return error.TerminalUnexpectedWrite;
        self.offset += sent;
        if (self.offset < self.current().keys.len) return;
        if (self.offset != self.current().keys.len) return error.TerminalUnexpectedWrite;
        self.offset = 0;
        self.index += 1;
        self.cursor = cursor;
        self.started = false;
        self.resized = false;
        self.deadline = proc.now(io, self.options.stage_timeout_ms);
    }
};
