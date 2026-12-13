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

pub const Usage = struct {
    input: u64 = 0,
    output: u64 = 0,
    cacheRead: u64 = 0,
    cacheWrite: u64 = 0,
    totalTokens: u64 = 0,

    pub fn add(self: *Usage, amount: Usage) void {
        self.input +|= amount.input;
        self.output +|= amount.output;
        self.cacheRead +|= amount.cacheRead;
        self.cacheWrite +|= amount.cacheWrite;
        self.totalTokens +|= amount.totalTokens;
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
            },
            .openai => {
                const prompt = count(obj, "prompt_tokens") orelse count(obj, "input_tokens") orelse return null;
                const details = get(obj, "prompt_tokens_details") orelse get(obj, "input_tokens_details") orelse Value.null;
                u.cacheRead = count(details, "cached_tokens") orelse 0;
                u.input = prompt -| u.cacheRead;
                u.output = count(obj, "completion_tokens") orelse count(obj, "output_tokens") orelse return null;
                total = count(obj, "total_tokens");
            },
            .anthropic => {
                u.input = count(obj, "input_tokens") orelse return null;
                u.output = count(obj, "output_tokens") orelse return null;
                u.cacheRead = count(obj, "cache_read_input_tokens") orelse 0;
                u.cacheWrite = count(obj, "cache_creation_input_tokens") orelse 0;
            },
            .google => {
                const prompt = count(obj, "promptTokenCount") orelse return null;
                u.cacheRead = count(obj, "cachedContentTokenCount") orelse 0;
                u.input = prompt -| u.cacheRead;
                u.output = (count(obj, "candidatesTokenCount") orelse 0) +| (count(obj, "thoughtsTokenCount") orelse 0);
                total = count(obj, "totalTokenCount");
            },
        }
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
