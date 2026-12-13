//! Context accounting for the active branch, separate from lifetime usage
//! and billing. Pi estimates text from JS string lengths (UTF-16 units),
//! and treats a supplied image as roughly 1,200 tokens. This is a heuristic,
//! not a provider tokenizer or a guarantee that a request will fit.
const std = @import("std");
const Entry = @import("session.zig").SessionEntry;

pub const Policy = struct {
    context_window: ?usize = null,
    model_window: ?usize = null,
    reserve_tokens: ?usize = null,
    keep_recent_tokens: ?usize = null,

    pub fn window(self: Policy) ?usize {
        if (self.context_window) |custom| return @min(custom, self.model_window orelse custom);
        return self.model_window;
    }

    fn limits(self: Policy) Limits {
        const total = self.window();
        // Never allow subtraction underflow on small local models. Reserve
        // at most a quarter by default, and at most half for recent context.
        const reserve = if (total) |n|
            @min(self.reserve_tokens orelse @min(16384, n / 4), n -| 1)
        else
            self.reserve_tokens orelse 16384;
        const threshold = if (total) |n| n -| reserve else null;
        const keep = if (threshold) |n|
            @max(1, @min(self.keep_recent_tokens orelse @min(20000, n / 2), n))
        else
            self.keep_recent_tokens orelse 20000;
        return .{ .window = total, .reserve = reserve, .threshold = threshold, .keep = keep };
    }
};

const Limits = struct {
    window: ?usize,
    reserve: usize,
    threshold: ?usize,
    keep: usize,
};

pub const Inputs = struct {
    policy: Policy,
    system: []const u8,
    context: []const u8,
    schemas: []const u8,
    provider: ?[]const u8,
    api: ?[]const u8,
    model: ?[]const u8,
};

pub const Usage = struct {
    tokens: u64,
    contextWindow: ?usize,
    reserveTokens: usize,
    keepRecentTokens: usize,
    threshold: ?usize,
    lastUsageTokens: ?u64,
    estimatedTrailingTokens: usize,
    staticPromptEstimate: usize,
    activeMessages: usize,
    method: enum { usage_plus_tail, text_estimate },
};

fn units(text: []const u8) usize {
    return std.unicode.calcUtf16LeLen(text) catch text.len;
}

fn tokens(chars: usize) usize {
    return chars / 4 + @as(usize, @intFromBool(chars % 4 != 0));
}

pub fn pendingTokens(message: []const u8, images: usize) usize {
    return tokens(units(message) +| images *| 4800);
}

pub fn entryTokens(entry: *const Entry) usize {
    const calls = if (entry.tool_calls_json) |v| units(v) else 0;
    return tokens(units(entry.content) +| calls);
}

fn same(active: ?[]const u8, archived: ?[]const u8) bool {
    if (active) |name| return std.mem.eql(u8, name, archived orelse return false);
    return true;
}

fn anchor(entry: *const Entry, config: Inputs) ?u64 {
    // Compaction replays copies into the new branch. A usage record for
    // the original request is not a measurement of the shortened history.
    if (entry.kind != .message or entry.is_error or !std.mem.eql(u8, entry.role, "assistant")) return null;
    if (!same(config.model, entry.model) or !same(config.provider, entry.provider) or !same(config.api, entry.api)) return null;
    const usage = entry.usage orelse return null;
    const total = if (usage.totalTokens != 0) usage.totalTokens else usage.input +| usage.output +| usage.cacheRead +| usage.cacheWrite;
    return if (total != 0) total else null;
}

pub fn estimate(path: []const *const Entry, config: Inputs) Usage {
    const limits = config.policy.limits();
    const system = tokens(units(config.system) +| units(config.context) +| units(config.schemas));
    var tail: usize = 0;
    var reported: ?u64 = null;
    var i = path.len;
    while (i != 0) {
        i -= 1;
        const entry = path[i];
        if (anchor(entry, config)) |observed| {
            reported = observed;
            break;
        }
        tail +|= entryTokens(entry);
    }
    return .{
        .tokens = (reported orelse @as(u64, system)) +| tail,
        .contextWindow = limits.window,
        .reserveTokens = limits.reserve,
        .keepRecentTokens = limits.keep,
        .threshold = limits.threshold,
        .lastUsageTokens = reported,
        .estimatedTrailingTokens = tail,
        .staticPromptEstimate = system,
        .activeMessages = path.len,
        .method = if (reported != null) .usage_plus_tail else .text_estimate,
    };
}

pub const Plan = struct { keep: usize, summary_bytes: usize };

/// For a known window, compact before sending the new input. The caller
/// never splits an assistant request from its tool results. When even the
/// latest group cannot fit, keep the original rather than discarding it.
pub fn plan(path: []const *const Entry, usage: Usage, pending: usize) ?Plan {
    const threshold = usage.threshold orelse return if (path.len >= 80) .{ .keep = 20, .summary_bytes = 8192 } else null;
    if (usage.tokens +| pending <= threshold or path.len < 3) return null;
    const remaining = threshold -| usage.staticPromptEstimate -| pending;
    const goal = @min(usage.keepRecentTokens, remaining -| 32);
    var start = path.len;
    var kept: usize = 0;
    while (start != 0 and (start == path.len or kept < goal)) {
        start -= 1;
        kept +|= entryTokens(path[start]);
    }
    while (start != 0 and std.mem.eql(u8, path[start].role, "tool")) {
        start -= 1;
        kept +|= entryTokens(path[start]);
    }
    if (start <= 1 or remaining -| kept < 32) return null;
    return .{ .keep = path.len - start, .summary_bytes = @min(8192, (remaining - kept) *| 4) };
}

test "usage anchor skips other models, errors and replayed messages, never double counts cached tokens" {
    const info = Inputs{ .policy = .{ .model_window = 10000 }, .system = "abc", .context = "", .schemas = "", .model = "M", .provider = null, .api = null };
    const first = Entry{ .id = "a", .parent_id = null, .role = "assistant", .content = "abc", .model = "M", .usage = .{ .input = 12, .output = 7, .cacheRead = 9 } };
    var second = first;
    second.model = "other";
    var third = first;
    third.is_error = true;
    var fourth = first;
    fourth.kind = .replay;
    const usage = estimate(&.{ &first, &second, &third, &fourth }, info);
    try std.testing.expectEqual(28, usage.lastUsageTokens.?);
    try std.testing.expectEqual(31, usage.tokens);
    try std.testing.expectEqual(7500, usage.threshold.?);
    try std.testing.expectEqual(3750, usage.keepRecentTokens);
    try std.testing.expectEqual(4, estimate(&.{ &second, &third, &fourth }, info).tokens);
    try std.testing.expectEqual(1202, pendingTokens("🙂🙂a", 1));
}

test "planning uses requested reserve, model cap, UTF-16 units and tool-safe boundary" {
    const info = Inputs{
        .policy = .{ .context_window = 2048, .model_window = 1024, .reserve_tokens = 128, .keep_recent_tokens = 1 },
        .system = "",
        .context = "",
        .schemas = "",
        .model = null,
        .provider = null,
        .api = null,
    };
    const first = Entry{ .id = "a", .parent_id = null, .role = "user", .content = "a" ** 3432 };
    const second = Entry{ .id = "b", .parent_id = "a", .role = "assistant", .content = "second" };
    const third = Entry{ .id = "c", .parent_id = "b", .role = "assistant", .content = "", .tool_calls_json = "[]" };
    const fourth = Entry{ .id = "d", .parent_id = "c", .role = "tool", .content = "result" };
    const path = &[_]*const Entry{ &first, &second, &third, &fourth };
    const usage = estimate(path, info);
    try std.testing.expectEqual(896, usage.threshold.?);
    try std.testing.expect(plan(path, usage, 0) == null);
    try std.testing.expectEqual(2, plan(path, usage, 50).?.keep);
    try std.testing.expect(plan(path, usage, 2048) == null);
}
