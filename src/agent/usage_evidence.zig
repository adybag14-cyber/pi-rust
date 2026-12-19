//! Evidence over existing typed usage counts, never costs or raw records.
const std = @import("std");
const Usage = @import("../ai/usage.zig").Usage;

pub const max_entries = 4096;

pub const Source = enum { observed, estimated, unavailable };

/// Observed means present in retained typed SDK evidence. It is not an
/// independent provider measurement, an invoice, a quota, or an account.
pub const Reading = struct {
    source: Source = .unavailable,
    tokens: ?u64 = null,
};

pub const Metric = struct {
    subtotal: Reading,
    observed_entries: usize,
    /// A plain cache zero may be omitted or a true zero after normalization.
    /// It is deliberately not counted as observed without presence evidence.
    ambiguous_zero_entries: usize,
    invalid_subset_entries: usize,
    /// Complete for the eligible retained records only, not for a provider.
    complete: bool,
};

pub const Recorded = struct {
    eligible_entries: usize,
    usage_entries: usize,
    input: Metric,
    output: Metric,
    cache_read: Metric,
    cache_write: Metric,
    // Subsets are never added to their containing counters.
    reasoning: Metric,
    image_output: Metric,
    cache_write_1h: Metric,
};

const Counter = struct {
    tokens: u64 = 0,
    observed: usize = 0,
    ambiguous_zero: usize = 0,
    invalid_subset: usize = 0,

    fn add(self: *Counter, value: u64) !void {
        self.tokens = std.math.add(u64, self.tokens, value) catch return error.UsageEvidenceOverflow;
        self.observed += 1;
    }

    fn addCounter(self: *Counter, value: u64, known_zero: bool) !void {
        if (value == 0 and !known_zero) {
            self.ambiguous_zero += 1;
            return;
        }
        try self.add(value);
    }

    fn addSubset(self: *Counter, value: ?u64, container: u64) !void {
        const amount = value orelse return;
        if (amount > container) {
            self.invalid_subset += 1;
            return;
        }
        try self.add(amount);
    }

    fn finish(self: Counter, eligible: usize) Metric {
        return .{
            .subtotal = if (self.observed == 0) .{} else .{ .source = .observed, .tokens = self.tokens },
            .observed_entries = self.observed,
            .ambiguous_zero_entries = self.ambiguous_zero,
            .invalid_subset_entries = self.invalid_subset,
            .complete = eligible != 0 and eligible == self.observed,
        };
    }
};

/// Zero only becomes an observation with an explicit admission witness.
pub const KnownZeros = struct {
    input: bool = false,
    output: bool = false,
    cache_read: bool = false,
    cache_write: bool = false,
};

/// Cost-free numbers copied at original admission, never a model/context
/// size estimate. Optional subsets retain their original presence.
pub const Original = struct {
    input: u64,
    output: u64,
    cache_read: u64,
    cache_write: u64,
    reasoning: ?u64,
    image_output: ?u64,
    cache_write_1h: ?u64,
    zero: KnownZeros,

    pub fn fromUsage(usage: Usage, zero: KnownZeros) Original {
        return .{
            .input = usage.input,
            .output = usage.output,
            .cache_read = usage.cacheRead,
            .cache_write = usage.cacheWrite,
            .reasoning = usage.reasoning,
            .image_output = usage.imageOutput,
            .cache_write_1h = usage.cacheWrite1h,
            .zero = zero,
        };
    }
};

/// Created by a caller that already knows which entries are eligible. On
/// overflow the entire projection is refused, never a partially summed result.
pub const Builder = struct {
    eligible: usize = 0,
    with_usage: usize = 0,
    input: Counter = .{},
    output: Counter = .{},
    cache_read: Counter = .{},
    cache_write: Counter = .{},
    reasoning: Counter = .{},
    image_output: Counter = .{},
    cache_write_1h: Counter = .{},

    pub fn add(self: *Builder, usage: ?Usage) !void {
        // Preserve the existing normalized SDK interpretation of input
        // and output. The original-provenance path uses explicit witnesses.
        return self.addOriginal(if (usage) |u| Original.fromUsage(u, .{ .input = true, .output = true }) else null);
    }

    pub fn addOriginal(self: *Builder, sample: ?Original) !void {
        if (self.eligible >= max_entries) return error.UsageEvidenceTooManyEntries;
        var next = self.*;
        next.eligible += 1;
        if (sample) |u| {
            next.with_usage += 1;
            try next.input.addCounter(u.input, u.zero.input);
            try next.output.addCounter(u.output, u.zero.output);
            try next.cache_read.addCounter(u.cache_read, u.zero.cache_read);
            try next.cache_write.addCounter(u.cache_write, u.zero.cache_write);
            try next.reasoning.addSubset(u.reasoning, u.output);
            try next.image_output.addSubset(u.image_output, u.output);
            try next.cache_write_1h.addSubset(u.cache_write_1h, u.cache_write);
        }
        self.* = next;
    }

    pub fn finish(self: Builder) Recorded {
        return .{
            .eligible_entries = self.eligible,
            .usage_entries = self.with_usage,
            .input = self.input.finish(self.eligible),
            .output = self.output.finish(self.eligible),
            .cache_read = self.cache_read.finish(self.eligible),
            .cache_write = self.cache_write.finish(self.eligible),
            .reasoning = self.reasoning.finish(self.eligible),
            .image_output = self.image_output.finish(self.eligible),
            .cache_write_1h = self.cache_write_1h.finish(self.eligible),
        };
    }
};

test "numeric usage evidence distinguishes typed zeros absent subsets and normalized cache zeros" {
    const t = std.testing;
    var builder: Builder = .{};
    const empty = builder.finish();
    try t.expectEqual(.unavailable, empty.input.subtotal.source);
    try t.expect(empty.input.subtotal.tokens == null and !empty.input.complete);
    try builder.add(.{
        .input = 0,
        .output = 1,
        .cacheRead = 3,
        .reasoning = 0,
        .imageOutput = 2, // outside its containing output field
        .cacheWrite1h = 0,
        .cost = .{ .total = 9876, .totalFromProvider = true },
    });
    const one = builder.finish();
    try t.expectEqualDeep(Reading{ .source = .observed, .tokens = 0 }, one.input.subtotal);
    try t.expect(one.input.complete);
    try t.expectEqualDeep(Reading{ .source = .observed, .tokens = 0 }, one.reasoning.subtotal);
    try t.expectEqualDeep(Reading{ .source = .observed, .tokens = 0 }, one.cache_write_1h.subtotal);
    try t.expectEqual(@as(usize, 1), one.cache_write.ambiguous_zero_entries);
    try t.expectEqual(.unavailable, one.cache_write.subtotal.source);
    try t.expectEqual(@as(usize, 1), one.image_output.invalid_subset_entries);
    try t.expectEqual(.unavailable, one.image_output.subtotal.source);
    const rendered = try std.json.Stringify.valueAlloc(t.allocator, one, .{});
    defer t.allocator.free(rendered);
    try t.expect(std.mem.indexOf(u8, rendered, "9876") == null);
    try t.expect(std.mem.indexOf(u8, rendered, "cost") == null);

    try builder.add(null);
    try builder.add(.{ .input = 4, .output = 5, .cacheWrite = 2 });
    const mixed = builder.finish();
    try t.expectEqual(@as(usize, 3), mixed.eligible_entries);
    try t.expectEqual(@as(usize, 2), mixed.usage_entries);
    try t.expectEqualDeep(Reading{ .source = .observed, .tokens = 4 }, mixed.input.subtotal);
    try t.expectEqual(@as(usize, 2), mixed.input.observed_entries);
    try t.expect(!mixed.input.complete and !mixed.reasoning.complete);
    try t.expectEqual(@as(usize, 1), mixed.reasoning.observed_entries);
    try t.expectEqual(@as(usize, 1), mixed.cache_read.ambiguous_zero_entries);
    try t.expectEqualDeep(Reading{ .source = .observed, .tokens = 2 }, mixed.cache_write.subtotal);
}

test "numeric usage evidence rejects overflow without advancing any counter" {
    const t = std.testing;
    var builder: Builder = .{};
    try builder.add(.{ .input = 6, .output = std.math.maxInt(u64) });
    const before = builder.finish();
    try t.expectError(error.UsageEvidenceOverflow, builder.add(.{ .input = 1, .output = 1 }));
    try t.expectEqualDeep(before, builder.finish());
}
