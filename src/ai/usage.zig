//! Provider-reported token counts. Missing usage is unknown, never estimated.
const std = @import("std");
const Value = std.json.Value;

fn get(obj: Value, key: []const u8) ?Value {
    return if (obj == .object) obj.object.get(key) else null;
}

fn count(obj: Value, key: []const u8) ?u64 {
    const n = get(obj, key) orelse return null;
    return if (n == .integer and n.integer >= 0) @intCast(n.integer) else null;
}

fn number(obj: Value, key: []const u8) ?f64 {
    const n = get(obj, key) orelse return null;
    const result: f64 = switch (n) {
        .float => n.float,
        .integer => @floatFromInt(n.integer),
        else => return null,
    };
    return if (result >= 0 and std.math.isFinite(result)) result else null;
}

pub const Cost = struct {
    input: f64 = 0,
    output: f64 = 0,
    cacheRead: f64 = 0,
    cacheWrite: f64 = 0,
    total: f64 = 0,
    totalFromProvider: bool = false,
    estimateSource: ?Source = null,

    pub const Source = enum { local, pi_ai_1_10_0 };

    fn parse(raw: ?Value) ?Cost {
        const obj = raw orelse return null;
        const source = get(obj, "totalFromProvider") orelse Value.null;
        const estimated = get(obj, "estimateSource") orelse Value.null;
        const from_provider = source == .bool and source.bool;
        return .{
            .input = number(obj, "input") orelse return null,
            .output = number(obj, "output") orelse return null,
            .cacheRead = number(obj, "cacheRead") orelse return null,
            .cacheWrite = number(obj, "cacheWrite") orelse return null,
            .total = number(obj, "total") orelse return null,
            .totalFromProvider = from_provider,
            .estimateSource = if (!from_provider and estimated == .string) std.meta.stringToEnum(Source, estimated.string) else null,
        };
    }
};

pub const Usage = struct {
    input: u64 = 0,
    output: u64 = 0,
    cacheRead: u64 = 0,
    cacheWrite: u64 = 0,
    totalTokens: u64 = 0,
    // These are subsets of existing counters, never extra output.
    reasoning: ?u64 = null,
    imageOutput: ?u64 = null,
    cacheWrite1h: ?u64 = null,
    cost: ?Cost = null,

    pub fn add(self: *Usage, amount: Usage) void {
        self.input +|= amount.input;
        self.output +|= amount.output;
        self.cacheRead +|= amount.cacheRead;
        self.cacheWrite +|= amount.cacheWrite;
        self.totalTokens +|= amount.totalTokens;
        if (amount.reasoning) |v| self.reasoning = (self.reasoning orelse 0) +| v;
        if (amount.imageOutput) |v| self.imageOutput = (self.imageOutput orelse 0) +| v;
        if (amount.cacheWrite1h) |v| self.cacheWrite1h = (self.cacheWrite1h orelse 0) +| v;
        // Do not turn missing price data into an apparent complete cost.
        self.cost = null;
    }

    pub fn parse(raw: ?Value, style: enum { pi, openai, anthropic, google }) ?Usage {
        const obj = raw orelse return null;
        var u: Usage = .{};
        var total: ?u64 = null;
        switch (style) {
            .pi => {
                u.input = count(obj, "input") orelse return null;
                u.output = count(obj, "output") orelse return null;
                u.cacheRead = count(obj, "cacheRead") orelse 0;
                u.cacheWrite = count(obj, "cacheWrite") orelse 0;
                total = count(obj, "totalTokens");
                u.reasoning = count(obj, "reasoning");
                u.imageOutput = count(obj, "imageOutput");
                u.cacheWrite1h = count(obj, "cacheWrite1h");
                u.cost = Cost.parse(get(obj, "cost"));
            },
            .openai => {
                const prompt = count(obj, "prompt_tokens") orelse count(obj, "input_tokens") orelse return null;
                const details = get(obj, "prompt_tokens_details") orelse get(obj, "input_tokens_details") orelse Value.null;
                u.cacheRead = count(details, "cached_tokens") orelse 0;
                if (u.cacheRead > prompt) return null;
                u.input = prompt - u.cacheRead;
                u.output = count(obj, "completion_tokens") orelse count(obj, "output_tokens") orelse return null;
                total = count(obj, "total_tokens");
                const output_details = get(obj, "completion_tokens_details") orelse get(obj, "output_tokens_details") orelse Value.null;
                u.reasoning = count(output_details, "reasoning_tokens");
                u.imageOutput = count(output_details, "image_tokens");
            },
            .anthropic => {
                u.input = count(obj, "input_tokens") orelse return null;
                u.output = count(obj, "output_tokens") orelse return null;
                u.cacheRead = count(obj, "cache_read_input_tokens") orelse 0;
                u.cacheWrite = count(obj, "cache_creation_input_tokens") orelse 0;
                if (get(obj, "cache_creation")) |creation| u.cacheWrite1h = count(creation, "ephemeral_1h_input_tokens");
            },
            .google => {
                const prompt = count(obj, "promptTokenCount") orelse return null;
                u.cacheRead = count(obj, "cachedContentTokenCount") orelse 0;
                if (u.cacheRead > prompt) return null;
                u.input = prompt - u.cacheRead;
                u.output = (count(obj, "candidatesTokenCount") orelse 0) +| (count(obj, "thoughtsTokenCount") orelse 0);
                u.reasoning = count(obj, "thoughtsTokenCount");
                total = count(obj, "totalTokenCount");
            },
        }
        if ((u.reasoning orelse 0) > u.output or (u.imageOutput orelse 0) > u.output or (u.cacheWrite1h orelse 0) > u.cacheWrite) return null;
        u.totalTokens = total orelse (u.input +| u.output +| u.cacheRead +| u.cacheWrite);
        return u;
    }
};

test "normalize usage without counting cache reads twice" {
    const gpa = std.testing.allocator;
    const o = try std.json.parseFromSlice(Value, gpa,
        \\{"prompt_tokens":50,"completion_tokens":10,"prompt_tokens_details":{"cached_tokens":31}}
    , .{});
    defer o.deinit();
    var u = Usage.parse(o.value, .openai).?;
    try std.testing.expectEqual(@as(u64, 19), u.input);
    try std.testing.expectEqual(@as(u64, 60), u.totalTokens);
    const a = try std.json.parseFromSlice(Value, gpa,
        \\{"input_tokens":15,"output_tokens":7,"cache_creation_input_tokens":12,"cache_read_input_tokens":128}
    , .{});
    defer a.deinit();
    u.add(Usage.parse(a.value, .anthropic).?);
    try std.testing.expectEqual(@as(u64, 222), u.totalTokens);
    try std.testing.expectEqual(@as(u64, 159), u.cacheRead);
    try std.testing.expect(Usage.parse(.null, .google) == null);
}

test "usage preserves optional Pi costs and reasoning subtotals" {
    var pi = try std.json.parseFromSlice(Value, std.testing.allocator,
        \\{"input":12,"output":10,"reasoning":3,"cost":{"input":0.1,"output":0.2,"cacheRead":0,"cacheWrite":0,"total":0.3,"totalFromProvider":true}}
    , .{});
    defer pi.deinit();
    const u = Usage.parse(pi.value, .pi).?;
    try std.testing.expectEqual(@as(u64, 22), u.totalTokens);
    try std.testing.expectEqual(@as(u64, 3), u.reasoning.?);
    try std.testing.expect(u.cost.?.totalFromProvider);
    try std.testing.expectEqual(@as(f64, 0.3), u.cost.?.total);
}
