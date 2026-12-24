//! Neutral, explicitly injected manual-summary attempt lifetime. No default
//! factory, model selection, provider lookup, credential access or transport.
const std = @import("std");
const ai = @import("../ai/root.zig");
const summary = @import("summary_provider.zig");
const model = @import("summary_model.zig");
const wire = @import("summary_decode.zig");
const numeric = @import("summary_receipt.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// The opened attempt's borrowed request client and optional owner-side
/// observation sink. Both must outlive the adapter and its joined worker.
pub const Host = struct {
    client: ai.ModelClient,
    timeout_ms: ?usize = null,
    observation_sink: ?model.ObservationSink = null,
};

/// Immutable ephemeral numeric observation. The physical model id is
/// borrowed until release; no saved usage, price, prompt or result text.
pub const Receipt = struct {
    format: wire.Format,
    physical_model_id: []const u8,
    raw_invoked: bool,
    observation: numeric.Receipt,
};

/// The operation owner releases a successfully opened attempt exactly once,
/// after all request work joins and guarded observation finalization runs.
/// Copying this record does not create another ownership right.
pub const Attempt = struct {
    host: Host,
    context: ?*anyopaque = null,
    close: ?*const fn (?*anyopaque, Allocator) void = null,
    read_receipt: ?*const fn (?*anyopaque) ?Receipt = null,

    /// Optional reader on the operation owner after guarded finalization
    /// (which already joined the request worker), or the releasing owner
    /// after the outer join. Never poll it concurrently. Null is absence,
    /// not zero; reading is non-consuming and does not release the client.
    pub fn receipt(self: Attempt) ?Receipt {
        return if (self.read_receipt) |read| read(self.context) else null;
    }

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
