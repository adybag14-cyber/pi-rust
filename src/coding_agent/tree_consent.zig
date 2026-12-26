const std = @import("std");
const session = @import("../agent/session.zig");
const preview = @import("branch_preview.zig");
const consent = @import("summary_confirmation.zig");
const attempt = @import("../agent/summary_attempt.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Sha = std.crypto.hash.sha2.Sha256;

pub const Host = struct {
    owner: *consent.Owner,
    session_generation: *const u64,
};

fn bytes(hash: *Sha, data: []const u8) void {
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, @intCast(data.len), .little);
    hash.update(&length);
    hash.update(data);
}

fn seal(a: Allocator, io: Io, host: Host, store: *const session.Store, chosen: []const u8, target: []const u8, opts: preview.GenerationOptions) ![32]u8 {
    if (!store.exists or store.session.dirty or store.session.foreign_source or store.session.parent_session != null or
        store.session.saved_hash == null or host.session_generation.* == std.math.maxInt(u64)) return error.StaleSummaryConfirmation;
    const path = store.path orelse return error.StaleSummaryConfirmation;
    if (chosen.len == 0 or target.len == 0 or chosen.len > 1024 or target.len > 1024 or opts.custom_instructions.len > 256)
        return error.InvalidSummaryInput;
    try store.ensureCurrent(io);
    const scratch = try a.alloc(u8, 8 * 1024 * 1024);
    defer a.free(scratch);
    var bounded = std.heap.FixedBufferAllocator.init(scratch);
    defer @memset(scratch, 0);
    const archive = store.session.toJsonl(bounded.allocator()) catch return error.SummaryConfirmationFrontierLimit;
    var hash = Sha.init(.{});
    hash.update("pi-zig owned tree confirmed branch v1");
    var numbers: [24]u8 = undefined;
    std.mem.writeInt(u64, numbers[0..8], host.session_generation.*, .little);
    std.mem.writeInt(u64, numbers[8..16], @intCast(opts.context_window orelse return error.SummaryLimit), .little);
    std.mem.writeInt(u64, numbers[16..24], @intCast(opts.policy.reserve_tokens), .little);
    hash.update(&numbers);
    bytes(&hash, @tagName(store.origin));
    bytes(&hash, store.dir);
    bytes(&hash, path);
    bytes(&hash, &store.session.saved_hash.?);
    bytes(&hash, archive);
    bytes(&hash, chosen);
    bytes(&hash, target);
    bytes(&hash, opts.custom_instructions);
    return hash.finalResult();
}

pub const Presented = struct {
    host: Host,
    store: *const session.Store,
    frontier: [32]u8,
    confirmation: *consent.Confirmation,
    scope: preview.GenerationScope,

    pub fn prepare(a: Allocator, io: Io, host: Host, store: *const session.Store, chosen: []const u8, target: []const u8, opts: preview.GenerationOptions) !Presented {
        const scope = try preview.generationScope(a, &store.session, target, opts);
        const frontier = try seal(a, io, host, store, chosen, target, opts);
        const confirmation = try host.owner.prepare(a, .branch);
        errdefer confirmation.deinit(a);
        const info = confirmation.details();
        if (info.physical_model_id.len == 0 or info.physical_model_id.len > 128) return error.UnsupportedSummaryModel;
        for (info.physical_model_id) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-._:/", c) == null)
            return error.UnsupportedSummaryModel;
        if (scope.bytes + opts.custom_instructions.len > info.input_bytes) return error.SummaryLimit;
        return .{ .host = host, .store = store, .frontier = frontier, .confirmation = confirmation, .scope = scope };
    }

    pub fn deinit(self: *Presented, a: Allocator) void {
        self.confirmation.decline();
        self.confirmation.deinit(a);
    }

    pub fn take(self: *Presented, a: Allocator, io: Io, store: *const session.Store, chosen: []const u8, target: []const u8, opts: preview.GenerationOptions) !attempt.OneShot {
        errdefer self.confirmation.decline();
        if (store != self.store or opts.policy.skip_prompt) return error.StaleSummaryConfirmation;
        const current = try seal(a, io, self.host, store, chosen, target, opts);
        if (!std.mem.eql(u8, &current, &self.frontier)) return error.StaleSummaryConfirmation;
        return self.confirmation.affirm();
    }
};
