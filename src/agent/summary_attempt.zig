//! Neutral, explicitly injected manual-summary attempt lifetime. No default
//! factory, model selection, provider lookup, credential access or transport.
const std = @import("std");
const ai = @import("../ai/root.zig");
const summary = @import("summary_provider.zig");
const model = @import("summary_model.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// The opened attempt's borrowed request client and optional owner-side
/// observation sink. Both must outlive the adapter and its joined worker.
pub const Host = struct {
    client: ai.ModelClient,
    timeout_ms: ?usize = null,
    observation_sink: ?model.ObservationSink = null,
};

/// The operation owner releases a successfully opened attempt exactly once,
/// after all request work joins and guarded observation finalization runs.
/// Copying this record does not create another ownership right.
pub const Attempt = struct {
    host: Host,
    context: ?*anyopaque = null,
    close: ?*const fn (?*anyopaque, Allocator) void = null,

    pub fn release(self: Attempt, a: Allocator) void {
        if (self.close) |close| close(self.context, a);
    }
};

/// The caller owns a fresh control for this explicit request. The factory
/// borrows it, must supply distinct client/receipt state, and returns no
/// releasable attempt on error. Merely offering this capability may not
/// open an attempt; only an explicitly requested summary does so.
pub const Factory = struct {
    context: ?*anyopaque = null,
    open: *const fn (?*anyopaque, Allocator, Io, *summary.AttemptControl) anyerror!Attempt,
};
