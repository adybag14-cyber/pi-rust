//! Pi chat pricing, in USD per million tokens. Attach estimates only to
//! measured counters at response time; never reprice historical records.
const std = @import("std");
const Usage = @import("usage.zig").Usage;
const Cost = @import("usage.zig").Cost;

pub const Tier = struct {
    inputTokensAbove: usize,
    input: f64,
    output: f64,
    cacheRead: ?f64 = null,
    cacheWrite: ?f64 = null,
};

pub const Rates = struct {
    input: f64,
    output: f64,
    cacheRead: ?f64 = null,
    cacheWrite: ?f64 = null,
    tiers: ?[]const Tier = null,

    fn validateRates(rates: anytype) !void {
        for ([_]f64{ rates.input, rates.output, rates.cacheRead orelse 0, rates.cacheWrite orelse 0 }) |value| {
            if (!std.math.isFinite(value) or value < 0) return error.InvalidModelCost;
        }
    }

    pub fn validate(self: Rates) !void {
        try validateRates(self);
        var last: usize = 0;
        const tiers = self.tiers orelse return;
        if (tiers.len > 32) return error.InvalidModelCost;
        for (tiers) |tier| {
            if (tier.inputTokensAbove <= last) return error.InvalidModelCost;
            last = tier.inputTokensAbove;
            try validateRates(tier);
        }
    }
};

pub const ImageOutputRate = struct {
    usd_per_million_tokens: f64,

    pub fn validate(self: ImageOutputRate) !void {
        if (!std.math.isFinite(self.usd_per_million_tokens) or self.usd_per_million_tokens < 0)
            return error.InvalidModelCost;
    }
};

/// Caller-declared complete partition of this response's measured output.
/// Non-image output includes reported reasoning; neither bucket is additive.
pub const ImageOutputSplit = struct {
    non_image_tokens: u64,
    image_tokens: u64,
};

pub const PriceBook = struct {
    rates: Rates,
    source: Cost.Source,
    image_output_rate: ?ImageOutputRate = null,

    pub fn apply(self: PriceBook, u: *Usage) void {
        self.applyWithImageSplit(u, null);
    }

    pub fn applyWithImageSplit(self: PriceBook, u: *Usage, split: ?ImageOutputSplit) void {
        if (u.cost != null) return;
        const image_charge: ?struct { counts: ImageOutputSplit, rate: f64 } = image: {
            if (self.image_output_rate) |image_rate| {
                if (self.source != .local) return;
                image_rate.validate() catch return;
                const counts = split orelse return;
                const observed = u.imageOutput orelse return;
                if (observed != counts.image_tokens or observed > u.output or counts.non_image_tokens != u.output - observed or
                    (u.reasoning orelse 0) > counts.non_image_tokens) return;
                break :image .{ .counts = counts, .rate = image_rate.usd_per_million_tokens };
            }
            if (split != null or (u.imageOutput orelse 0) != 0) return;
            break :image null;
        };
        self.rates.validate() catch return;
        const long = u.cacheWrite1h orelse 0;
        if (long > u.cacheWrite) return;
        const short = u.cacheWrite - long;
        const billed_input = @as(u128, u.input) + u.cacheRead + u.cacheWrite;
        var rate = self.rates;
        // Strict boundary, whole request (not incremental token bands).
        for (self.rates.tiers orelse &.{}) |tier| {
            if (billed_input <= tier.inputTokensAbove) break;
            rate = .{ .input = tier.input, .output = tier.output, .cacheRead = tier.cacheRead, .cacheWrite = tier.cacheWrite };
        }
        if ((u.cacheRead > 0 and rate.cacheRead == null) or (short > 0 and rate.cacheWrite == null)) return;
        var price = Cost{
            .input = usd(u.input, rate.input),
            .output = if (image_charge) |charge|
                usd(charge.counts.non_image_tokens, rate.output) + usd(charge.counts.image_tokens, charge.rate)
            else
                usd(u.output, rate.output),
            .cacheRead = usd(u.cacheRead, rate.cacheRead orelse 0),
            .cacheWrite = usd(short, rate.cacheWrite orelse 0) + 2 * usd(long, rate.input),
            .estimateSource = self.source,
        };
        price.total = price.input + price.output + price.cacheRead + price.cacheWrite;
        if (std.math.isFinite(price.total)) u.cost = price;
    }

    fn usd(tokens: u64, rate: f64) f64 {
        return @as(f64, @floatFromInt(tokens)) * (rate / 1_000_000);
    }
};

test "match tiers strictly above cached input and charge one-hour cache at twice input" {
    const book = PriceBook{ .source = .pi_ai_1_10_0, .rates = .{ .input = 1, .output = 2, .cacheRead = 0.5, .cacheWrite = 1.25, .tiers = &.{
        .{ .inputTokensAbove = 100, .input = 3, .output = 5, .cacheRead = 0.75, .cacheWrite = 4 },
        .{ .inputTokensAbove = 200, .input = 8, .output = 9, .cacheRead = 1, .cacheWrite = 10 },
    } } };
    var usage = Usage{ .input = 80, .cacheRead = 10, .cacheWrite = 10, .cacheWrite1h = 8, .output = 7 };
    for ([_]u64{ 80, 81, 180, 181 }, [_]f64{ 117.5, 341.5, 638.5, 1669 }) |input, expected| {
        usage.input = input;
        usage.cost = null;
        book.apply(&usage);
        try std.testing.expectApproxEqAbs(expected / 1e6, usage.cost.?.total, 1e-12);
        try std.testing.expectEqual(Cost.Source.pi_ai_1_10_0, usage.cost.?.estimateSource.?);
        try std.testing.expect(!usage.cost.?.totalFromProvider);
    }
}

test "never overwrite known charges or imply free unknown pricing" {
    const book = PriceBook{ .source = .local, .rates = .{ .input = 1, .output = 2 } };
    var u = Usage{ .cacheWrite = 3 };
    book.apply(&u);
    try std.testing.expect(u.cost == null);
    u.cacheWrite1h = 3;
    book.apply(&u);
    try std.testing.expectApproxEqAbs(@as(f64, 6e-6), u.cost.?.total, 1e-12);
    u.cost = .{ .totalFromProvider = true, .total = 23 };
    book.apply(&u);
    try std.testing.expectEqual(@as(f64, 23), u.cost.?.total);
    for ([_]Usage{ .{ .cacheRead = 1 }, .{ .imageOutput = 1, .output = 2 }, .{ .cacheWrite1h = 100 } }) |item| {
        u = item;
        book.apply(&u);
        try std.testing.expect(u.cost == null);
    }
}

test "declared image pricing partitions measured output and preserves full-request tiers" {
    const t = std.testing;
    const book: PriceBook = .{
        .source = .local,
        .rates = .{ .input = 2, .output = 3, .cacheRead = 1, .tiers = &.{
            .{ .inputTokensAbove = 10, .input = 4, .output = 5, .cacheRead = 2 },
        } },
        .image_output_rate = .{ .usd_per_million_tokens = 11 },
    };
    const split: ImageOutputSplit = .{ .non_image_tokens = 6, .image_tokens = 4 };
    for ([_]u64{ 9, 10 }, [_]f64{ 62, 74 }, [_]f64{ 81, 116 }) |input, output_cost, total| {
        var u: Usage = .{ .input = input, .output = 10, .cacheRead = 1, .imageOutput = 4, .reasoning = 3, .totalTokens = input + 11 };
        book.applyWithImageSplit(&u, split);
        try t.expectApproxEqAbs(output_cost / 1e6, u.cost.?.output, 1e-12);
        try t.expectApproxEqAbs(total / 1e6, u.cost.?.total, 1e-12);
        try t.expectEqual(Cost.Source.local, u.cost.?.estimateSource.?);
        try t.expect(!u.cost.?.totalFromProvider);
        try t.expectEqual(@as(u64, 10), u.output);
        try t.expectEqual(@as(?u64, 4), u.imageOutput);
    }
}

test "declared image pricing accepts explicit zero but refuses unknown and ambiguous splits" {
    const t = std.testing;
    const book: PriceBook = .{
        .source = .local,
        .rates = .{ .input = 2, .output = 3 },
        .image_output_rate = .{ .usd_per_million_tokens = 0 },
    };
    var explicit_zero: Usage = .{ .input = 1, .output = 5, .imageOutput = 0 };
    book.applyWithImageSplit(&explicit_zero, .{ .non_image_tokens = 5, .image_tokens = 0 });
    try t.expectApproxEqAbs(@as(f64, 17e-6), explicit_zero.cost.?.total, 1e-12);

    const split: ImageOutputSplit = .{ .non_image_tokens = 3, .image_tokens = 2 };
    var priced_zero: Usage = .{ .input = 1, .output = 5, .imageOutput = 2 };
    book.applyWithImageSplit(&priced_zero, split);
    try t.expectApproxEqAbs(@as(f64, 11e-6), priced_zero.cost.?.total, 1e-12);
    var reported_zero: Usage = .{ .output = 5, .imageOutput = 2, .cost = .{ .totalFromProvider = true } };
    book.applyWithImageSplit(&reported_zero, split);
    try t.expect(reported_zero.cost.?.totalFromProvider and reported_zero.cost.?.total == 0);
    try t.expect(reported_zero.cost.?.estimateSource == null);

    for ([_]Usage{
        .{ .output = 5 },
        .{ .output = 5, .imageOutput = 1 },
        .{ .output = 4, .imageOutput = 2 },
        .{ .output = 5, .imageOutput = 2, .reasoning = 4 },
        .{ .output = 5, .imageOutput = 2, .cacheRead = 1 },
    }) |fixture| {
        var u = fixture;
        book.applyWithImageSplit(&u, split);
        try t.expect(u.cost == null);
    }

    var missing = PriceBook{ .source = .local, .rates = book.rates };
    var receipt: Usage = .{ .output = 5, .imageOutput = 2 };
    missing.applyWithImageSplit(&receipt, split);
    try t.expect(receipt.cost == null);
    missing.image_output_rate = .{ .usd_per_million_tokens = -1 };
    missing.applyWithImageSplit(&receipt, split);
    try t.expect(receipt.cost == null);
    var published = book;
    published.source = .pi_ai_1_10_0;
    published.applyWithImageSplit(&receipt, split);
    try t.expect(receipt.cost == null);
    book.apply(&receipt);
    try t.expect(receipt.cost == null);
}

test "declared image pricing does not store overflowing split or total" {
    const t = std.testing;
    const book: PriceBook = .{
        .source = .local,
        .rates = .{ .input = 1, .output = 1 },
        .image_output_rate = .{ .usd_per_million_tokens = 1e300 },
    };
    const maximum = std.math.maxInt(u64);
    var u: Usage = .{ .output = maximum, .imageOutput = maximum };
    book.applyWithImageSplit(&u, .{ .non_image_tokens = 1, .image_tokens = maximum });
    try t.expect(u.cost == null);
    book.applyWithImageSplit(&u, .{ .non_image_tokens = 0, .image_tokens = maximum });
    try t.expect(u.cost == null);
}
