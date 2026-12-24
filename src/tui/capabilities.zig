//! Explicit terminal-only fallbacks. Never query terminal private state.
const std = @import("std");
const Io = std.Io;
const render = @import("render.zig");

fn override(value: ?[]const u8) ?bool {
    const v = value orelse return null;
    if (std.mem.eql(u8, v, "1")) return true;
    if (std.mem.eql(u8, v, "0")) return false;
    return null;
}

pub fn hardwareCursor(profile: bool, process: ?[]const u8) bool {
    return override(process) orelse profile;
}

pub fn links(profile: ?bool, process: ?[]const u8) bool {
    // No autodetection. A positive profile or exact process opt-in is
    // still filtered by the existing HTTP(S)-only renderer and TTY gate.
    return profile orelse (override(process) orelse false);
}

pub const ProgramState = enum {
    idle,
    working,
    blocked_question,
    blocked_permission,
    done,
    failed,
    clear,

    pub fn encode(self: ProgramState) []const u8 {
        return switch (self) {
            .idle => "\x1b]7501;state=idle:app=pi\x1b\\",
            .working => "\x1b]7501;state=working:app=pi\x1b\\",
            .blocked_question => "\x1b]7501;state=blocked:kind=question:app=pi\x1b\\",
            .blocked_permission => "\x1b]7501;state=blocked:kind=permission:app=pi\x1b\\",
            .done => "\x1b]7501;state=done:app=pi\x1b\\",
            .failed => "\x1b]7501;state=error:app=pi\x1b\\",
            .clear => "\x1b]7501;state=clear:app=pi\x1b\\",
        };
    }
};

pub const ProgramStatus = struct {
    io: Io,
    enabled: bool,
    settled: ?*ProgramState = null,

    /// Manual opt-in only. Multiplexers and dumb/redirected terminals are
    /// inert, and no identity, prompt, reply or error text can be encoded.
    pub fn allowed(terminal: bool, opt_in: ?[]const u8, kind: ?[]const u8, multiplexer: bool) bool {
        const term = kind orelse "";
        return terminal and !multiplexer and (override(opt_in) orelse false) and
            !std.mem.eql(u8, term, "dumb") and !std.mem.startsWith(u8, term, "tmux") and
            !std.mem.startsWith(u8, term, "screen");
    }

    pub fn report(self: ProgramStatus, state: ProgramState) void {
        if (!self.enabled) return;
        if (self.settled) |settled| switch (state) {
            .idle, .done, .failed => settled.* = state,
            else => {},
        };
        render.writeAll(self.io, state.encode()) catch {};
    }

    pub fn restoreSettled(self: ProgramStatus) void {
        const state: ProgramState = if (self.settled) |settled| switch (settled.*) {
            .idle, .done, .failed => settled.*,
            else => .idle,
        } else .idle;
        self.report(state);
    }
};

test "explicit terminal capability overrides keep unset, malformed and profile choices distinct" {
    const t = std.testing;
    try t.expect(hardwareCursor(false, "1"));
    try t.expect(!hardwareCursor(true, "0"));
    try t.expect(!hardwareCursor(false, "auto"));
    try t.expect(hardwareCursor(true, "true"));
    try t.expect(!links(null, null));
    try t.expect(links(null, "1"));
    try t.expect(!links(null, "auto"));
    try t.expect(!links(false, "1"));
    try t.expect(links(true, "0"));
}

test "program reports allow only manual non-multiplexed tty and encode no private data" {
    const t = std.testing;
    try t.expect(ProgramStatus.allowed(true, "1", "xterm-256color", false));
    try t.expect(!ProgramStatus.allowed(false, "1", "xterm-256color", false));
    try t.expect(!ProgramStatus.allowed(true, "0", "xterm-256color", false));
    try t.expect(!ProgramStatus.allowed(true, "true", "xterm-256color", false));
    try t.expect(!ProgramStatus.allowed(true, "1", "dumb", false));
    try t.expect(!ProgramStatus.allowed(true, "1", "screen-256color", false));
    try t.expect(!ProgramStatus.allowed(true, "1", "tmux-256color", false));
    try t.expect(!ProgramStatus.allowed(true, "1", "xterm-256color", true));
    try t.expectEqualStrings("\x1b]7501;state=error:app=pi\x1b\\", ProgramState.failed.encode());
    try t.expectEqualStrings("\x1b]7501;state=blocked:kind=question:app=pi\x1b\\", ProgramState.blocked_question.encode());
    try t.expectEqualStrings("\x1b]7501;state=blocked:kind=permission:app=pi\x1b\\", ProgramState.blocked_permission.encode());
    for (std.meta.tags(ProgramState)) |state| {
        try t.expect(std.mem.startsWith(u8, state.encode(), "\x1b]7501;state="));
        try t.expect(std.mem.endsWith(u8, state.encode(), ":app=pi\x1b\\"));
        try t.expect(std.mem.indexOf(u8, state.encode(), "msg=") == null);
    }
}
