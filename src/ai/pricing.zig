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

pub const PriceBook = struct {
    rates: Rates,
    source: Cost.Source,

    pub fn apply(self: PriceBook, u: *Usage) void {
        if (u.cost != null or (u.imageOutput orelse 0) != 0) return;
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
            .output = usd(u.output, rate.output),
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
