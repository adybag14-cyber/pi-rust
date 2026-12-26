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

test "owned tree presentation seals the selected original, effective parent, literal instructions, generation and current archive" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(t.io, &buf)];
    var store = try session.Store.open(a, t.io, dir, dir, .{ .session_id = "typed-tree-offer-seal" });
    defer store.deinit();
    const parent = try store.session.appendMessage(null, "assistant", "fictional parent", null, null);
    const chosen = try store.session.appendMessage(parent, "user", "/quit literal draft", null, null);
    _ = try store.session.appendMessage(parent, "assistant", "outgoing", null, null);
    try store.save(t.io);
    const before = try store.session.toJsonl(a);
    defer a.free(before);
    // Capturing local scope must not consult any model or create an attempt.
    var never_open: consent.Owner = undefined;
    var generation: u64 = 19;
    const host: Host = .{ .owner = &never_open, .session_generation = &generation };
    const opts: preview.GenerationOptions = .{ .policy = .{}, .context_window = 32_768, .custom_instructions = "fictional focus" };
    const scope = try preview.generationScope(a, &store.session, parent, opts);
    try t.expectEqual(@as(usize, 1), scope.eligible);
    try t.expectEqual(@as(usize, 0), scope.withheld);
    try t.expectEqual(@as(usize, "outgoing".len), scope.bytes);
    const initial = try seal(a, t.io, host, &store, chosen, parent, opts);
    try t.expectEqual(initial, try seal(a, t.io, host, &store, chosen, parent, opts));
    try t.expect(!std.meta.eql(initial, try seal(a, t.io, host, &store, parent, parent, opts)));
    try t.expect(!std.meta.eql(initial, try seal(a, t.io, host, &store, chosen, chosen, opts)));
    var other = opts;
    other.custom_instructions = "fictional Focus";
    try t.expect(!std.meta.eql(initial, try seal(a, t.io, host, &store, chosen, parent, other)));
    generation += 1;
    try t.expect(!std.meta.eql(initial, try seal(a, t.io, host, &store, chosen, parent, opts)));
    var zero: [0]u8 = .{};
    var exhausted = std.heap.FixedBufferAllocator.init(&zero);
    try t.expectError(error.OutOfMemory, seal(exhausted.allocator(), t.io, host, &store, chosen, parent, opts));
    generation = std.math.maxInt(u64);
    try t.expectError(error.StaleSummaryConfirmation, seal(a, t.io, host, &store, chosen, parent, opts));
    const after = try store.session.toJsonl(a);
    defer a.free(after);
    try t.expectEqualStrings(before, after);
    try store.ensureCurrent(t.io);
}
