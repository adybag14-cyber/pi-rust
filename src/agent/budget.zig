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

/// Pi's optional stats field uses explicit nulls until there is a fresh
/// measured context after compaction. The local estimate stays available
/// separately for preflight budgeting even during that interval.
pub const ContextUsage = struct {
    tokens: ?u64,
    contextWindow: usize,
    percent: ?f64,

    pub fn jsonStringify(self: ContextUsage, out: *std.json.Stringify) !void {
        try out.beginObject();
        try out.objectField("tokens");
        try out.write(self.tokens);
        try out.objectField("contextWindow");
        try out.write(self.contextWindow);
        try out.objectField("percent");
        try out.write(self.percent);
        try out.endObject();
    }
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
    awaitingFreshUsage: bool = false,

    pub fn forStats(self: Usage) ?ContextUsage {
        const window = self.contextWindow orelse return null;
        if (window == 0) return null;
        return .{
            .tokens = if (self.awaitingFreshUsage) null else self.tokens,
            .contextWindow = window,
            .percent = if (self.awaitingFreshUsage) null else @as(f64, @floatFromInt(self.tokens)) * 100 / @as(f64, @floatFromInt(window)),
        };
    }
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
    if (entry.terminalDiagnostic()) return 0;
    const calls = if (entry.tool_calls_json) |v| units(v) else 0;
    return tokens(units(entry.content) +| calls);
}

/// Post-compaction report only. Unlike conservative request preflight,
/// measure projected messages independently and omit wrapper IDs, provider
/// metadata and role markers. This never changes eligibility for compaction.
/// Unknown legacy calls are not a zero-token message.
pub fn projectedTokens(gpa: std.mem.Allocator, entries: []const Entry) !?usize {
    const wire = @import("../ai/wire.zig");
    var total: usize = 0;
    for (entries) |*entry| {
        if (entry.terminalDiagnostic()) continue;
        var chars = units(entry.content);
        if (entry.tool_calls_json) |raw| {
            if (raw.len > 1024 * 1024) return null;
            // Do not resize a scratch allocation speculatively at commit.
            // Free each parsed envelope before counting the next message.
            var scratch = std.heap.ArenaAllocator.init(gpa);
            defer scratch.deinit();
            const a = scratch.allocator();
            const calls = wire.uses(a, raw) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
            for (calls) |call| {
                const arguments = try wire.arguments(a, call.function.arguments);
                const encoded = try std.json.Stringify.valueAlloc(a, arguments, .{});
                chars +|= units(call.function.name) +| units(encoded);
            }
        }
        total +|= tokens(chars);
    }
    return total;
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
    var reset = false;
    var i = path.len;
    while (i != 0) {
        i -= 1;
        const entry = path[i];
        if (entry.terminalDiagnostic()) continue;
        if (entry.context_reset or entry.kind == .summary) reset = true;
        if (!reset) if (anchor(entry, config)) |observed| {
            reported = observed;
            break;
        };
        tail +|= entryTokens(entry);
    }
    return .{
        .tokens = (reported orelse @as(u64, system)) +| tail,
        .contextWindow = limits.window,
        .reserveTokens = limits.reserve,
        .keepRecentTokens = limits.keep,
        .threshold = limits.threshold,
        .lastUsageTokens = reported,
        .awaitingFreshUsage = reset,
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
    if (usage.threshold == null) return if (path.len >= 80) .{ .keep = 20, .summary_bytes = 8192 } else null;
    return planKeepingSuffix(path, usage, pending, 0);
}

/// A between-turn projection must keep the complete in-flight user and tool
/// suffix even when the recent-token goal is smaller. Unknown windows and
/// projections with no safely removable prefix are not eligible here.
pub fn planKeepingSuffix(path: []const *const Entry, usage: Usage, pending: usize, minimum_keep: usize) ?Plan {
    const threshold = usage.threshold orelse return null;
    if (minimum_keep > path.len) return null;
    const boundary = path.len - minimum_keep;
    if (usage.tokens +| pending <= threshold or path.len < 3) return null;
    const remaining = threshold -| usage.staticPromptEstimate -| pending;
    const goal = @min(usage.keepRecentTokens, remaining -| 32);
    var start = path.len;
    var kept: usize = 0;
    while (start != 0 and (start == path.len or start > boundary or kept < goal)) {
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

test "planning keeps the complete in-flight suffix or declines the projection" {
    const past = Entry{ .id = "a", .parent_id = null, .role = "user", .content = "x" ** 4096 };
    const answered = Entry{ .id = "b", .parent_id = "a", .role = "assistant", .content = "answered" };
    const active = Entry{ .id = "c", .parent_id = "b", .role = "user", .content = "active question" };
    const calls = Entry{ .id = "d", .parent_id = "c", .role = "assistant", .content = "", .tool_calls_json = "[]" };
    const one = Entry{ .id = "e", .parent_id = "d", .role = "tool", .content = "output a" };
    const two = Entry{ .id = "f", .parent_id = "e", .role = "tool", .content = "output b" };
    const path = &[_]*const Entry{ &past, &answered, &active, &calls, &one, &two };
    const usage = estimate(path, .{
        .policy = .{ .context_window = 1024, .reserve_tokens = 64, .keep_recent_tokens = 1 },
        .system = "",
        .context = "",
        .schemas = "",
        .provider = null,
        .api = null,
        .model = null,
    });
    try std.testing.expectEqual(3, plan(path, usage, 0).?.keep);
    try std.testing.expectEqual(4, planKeepingSuffix(path, usage, 0, 4).?.keep);
    try std.testing.expect(planKeepingSuffix(path, usage, 0, 5) == null);
    try std.testing.expect(planKeepingSuffix(path, usage, 954, 4) == null);
    var unknown = usage;
    unknown.threshold = null;
    try std.testing.expect(planKeepingSuffix(path, unknown, 0, 4) == null);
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

test "stale counts survive for accounting but not context measurement" {
    const info = Inputs{ .policy = .{ .context_window = 2000 }, .system = "base", .context = "", .schemas = "", .model = null, .provider = null, .api = null };
    const first = Entry{ .id = "a", .parent_id = null, .role = "assistant", .content = "abc", .usage = .{ .totalTokens = 1800 } };
    const edit = Entry{ .id = "b", .parent_id = "a", .role = "user", .content = "next", .context_reset = true };
    const stale = estimate(&.{ &first, &edit }, info);
    try std.testing.expectEqual(3, stale.tokens);
    try std.testing.expect(stale.forStats().?.tokens == null);
    try std.testing.expect(stale.forStats().?.percent == null);
    const fresh = Entry{ .id = "c", .parent_id = "b", .role = "assistant", .content = "abc", .usage = .{ .totalTokens = 100 } };
    const restored = estimate(&.{ &first, &edit, &fresh }, info);
    try std.testing.expectEqual(100, restored.forStats().?.tokens.?);
    try std.testing.expectEqual(5, restored.forStats().?.percent.?);
}

test "projected token counts round each UTF-16 message separately and exclude call envelopes" {
    const t = std.testing;
    const a = t.allocator;
    const calls =
        \\[{"id":"long-not-counted","function":{"name":"read","arguments":"{ \"x\": \"🙂\" }"}},
        \\ {"id":"another","function":{"name":"ls","arguments":"{}"}}]
    ;
    const data = [_]Entry{
        .{ .id = "a", .parent_id = null, .role = "user", .content = "🙂🙂x" },
        .{ .id = "b", .parent_id = "a", .role = "assistant", .content = "⭐", .tool_calls_json = calls },
        .{ .id = "c", .parent_id = "b", .role = "tool", .content = "é" },
    };
    // 5 -> 2; 1 + 4 + 10 + 2 + 2 -> 5; 1 -> 1.
    try t.expectEqual(8, (try projectedTokens(a, &data)).?);
    var legacy = data[1];
    legacy.tool_calls_json = "[{}]";
    try t.expect(try projectedTokens(a, &.{legacy}) == null);
}
