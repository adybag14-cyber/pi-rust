const std = @import("std");

pub const Purpose = enum { compaction, branch };
pub const Row = struct { role: []const u8, text: []const u8 };
pub const Request = struct {
    purpose: Purpose,
    rows: []const Row,
    custom_instructions: []const u8,
};
pub const max_rows = 4096;
pub const max_input_bytes = 512 * 1024;
pub const max_output_bytes = 64 * 1024;
pub const max_instructions_bytes = 1024;

/// One explicitly guarded manual attempt. Only the submitter requests
/// cancellation, only the operation owner claims/finishes commitment.
/// The atomic claim is immediately before persistence (or in-memory swap).
/// A late cancellation never promises that a subsequent save will succeed.
pub const AttemptControl = struct {
    const State = enum(u8) { active, cancel_requested, committing, finished, finished_cancelled, finished_commit };
    pub const CancelResult = enum { requested, commitment_begun, finished };
    state: std.atomic.Value(State) = .init(.active),

    pub fn requestCancel(self: *AttemptControl) CancelResult {
        const prior = self.state.cmpxchgStrong(.active, .cancel_requested, .acq_rel, .acquire) orelse return .requested;
        return switch (prior) {
            .active => unreachable,
            .cancel_requested => .requested,
            .committing, .finished_commit => .commitment_begun,
            .finished, .finished_cancelled => .finished,
        };
    }

    pub fn cancelled(self: *const AttemptControl) bool {
        return switch (self.state.load(.acquire)) {
            .cancel_requested, .finished_cancelled => true,
            else => false,
        };
    }

    fn check(self: *const AttemptControl) !void {
        return switch (self.state.load(.acquire)) {
            .active => {},
            .cancel_requested, .finished_cancelled => error.Aborted,
            .committing, .finished, .finished_commit => error.SummaryAttemptAlreadyUsed,
        };
    }

    fn claim(self: *AttemptControl) !void {
        const prior = self.state.cmpxchgStrong(.active, .committing, .acq_rel, .acquire) orelse return;
        return if (prior == .cancel_requested) error.Aborted else error.SummaryAttemptAlreadyUsed;
    }

    /// A single owner publishes completion, even when persistence fails or
    /// no model was called. Repeated finalization never republishes usage.
    fn finish(self: *AttemptControl) bool {
        var prior = self.state.load(.acquire);
        while (true) {
            const final: State = switch (prior) {
                .active => .finished,
                .cancel_requested => .finished_cancelled,
                .committing => .finished_commit,
                .finished, .finished_cancelled, .finished_commit => return false,
            };
            prior = self.state.cmpxchgStrong(prior, final, .acq_rel, .acquire) orelse return true;
        }
    }
};

/// A synchronously borrowed, explicitly injected summarizer, not a model
/// client or a grant to send context. The host owns cancellation and callback
/// lifetime. The callback must not retain inputs or reenter the session.
pub const Provider = struct {
    context: ?*anyopaque = null,
    summarize: *const fn (?*anyopaque, Request, []u8) anyerror!usize,
    cancelled: ?*const fn (?*anyopaque) bool = null,
    attempt: ?*AttemptControl = null,
    on_finished: ?*const fn (?*anyopaque) void = null,

    pub fn checkCancelled(self: Provider) !void {
        if (self.cancelled) |check| if (check(self.context)) return error.Aborted;
        if (self.attempt) |control| try control.check();
    }

    /// Preserve the legacy final cancellation check with no installed
    /// guard. With a guard, the atomic claim settles the last possible race.
    pub fn claimCommit(self: Provider) !void {
        try self.checkCancelled();
        if (self.attempt) |control| try control.claim();
    }

    /// Called by the operation owner once its inner request has joined and
    /// any transaction outcome is known. No access to the store is granted.
    pub fn finishAttempt(self: Provider) void {
        if (self.attempt) |control| {
            if (control.finish()) if (self.on_finished) |observe| observe(self.context);
        }
    }

    pub fn generate(self: Provider, request: Request, output: []u8) ![]const u8 {
        if (request.rows.len == 0 or request.rows.len > max_rows or request.custom_instructions.len > max_instructions_bytes or
            output.len == 0 or output.len > max_output_bytes) return error.SummaryLimit;
        var left: usize = max_input_bytes;
        try charge(&left, request.custom_instructions);
        for (request.rows) |row| {
            if (row.role.len == 0) return error.InvalidSummaryInput;
            try charge(&left, row.role);
            try charge(&left, row.text);
        }
        try self.checkCancelled();
        // Initialize the bounded output before admitting untrusted length.
        @memset(output, 0);
        const n = self.summarize(self.context, request, output) catch |err| {
            // A failed terminal restoration must not be hidden by a
            // cancellation signal from the same attempted request.
            if (err == error.TerminalRestoreFailed) return err;
            try self.checkCancelled();
            return err;
        };
        try self.checkCancelled();
        if (n == 0 or n > output.len) return error.InvalidGeneratedSummary;
        const text = output[0..n];
        if (!validText(text) or @import("command_space.zig").trim(text).len == 0) return error.InvalidGeneratedSummary;
        return text;
    }
};

fn validText(text: []const u8) bool {
    return std.mem.indexOfScalar(u8, text, 0) == null and std.unicode.utf8ValidateSlice(text);
}

fn charge(left: *usize, text: []const u8) !void {
    if (text.len > left.*) return error.SummaryLimit;
    if (!validText(text)) return error.InvalidSummaryInput;
    left.* -= text.len;
}

test "summary terminal restoration failure survives cancellation without remapping other callback errors" {
    const t = std.testing;
    const Witness = struct {
        stopped: bool = false,
        restoration_failed: bool,

        fn check(ctx: ?*anyopaque) bool {
            const self: *const @This() = @ptrCast(@alignCast(ctx.?));
            return self.stopped;
        }

        fn generate(ctx: ?*anyopaque, _: Request, _: []u8) !usize {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.stopped = true;
            return if (self.restoration_failed) error.TerminalRestoreFailed else error.FictionalSummaryFailure;
        }
    };
    for ([_]bool{ false, true }) |restoration_failed| {
        var witness: Witness = .{ .restoration_failed = restoration_failed };
        const provider: Provider = .{ .context = &witness, .summarize = Witness.generate, .cancelled = Witness.check };
        const request: Request = .{ .purpose = .compaction, .rows = &.{.{ .role = "user", .text = "fictional" }}, .custom_instructions = "" };
        var output: [32]u8 = undefined;
        try t.expectError(if (restoration_failed) error.TerminalRestoreFailed else error.Aborted, provider.generate(request, &output));
        try t.expect(witness.stopped);
    }
}

test "manual summary atomic decision admits cancellation or commitment but never both" {
    const t = std.testing;
    var before: AttemptControl = .{};
    try t.expectEqual(.requested, before.requestCancel());
    try t.expectError(error.Aborted, before.claim());
    try t.expect(before.finish());
    try t.expect(!before.finish());
    try t.expect(before.cancelled());
    try t.expectEqual(.finished, before.requestCancel());

    var after: AttemptControl = .{};
    try after.claim();
    try t.expectEqual(.commitment_begun, after.requestCancel());
    try t.expect(!after.cancelled());
    try t.expectError(error.SummaryAttemptAlreadyUsed, after.claim());
    try t.expect(after.finish());
    try t.expect(!after.finish());
    try t.expectEqual(.commitment_begun, after.requestCancel());
}
