//! Read-only, terminal-local usage notices. Never schedules model work,
//! retries a request, estimates a bill or inspects prompt/reply contents.
const std = @import("std");
const session_mod = @import("../agent/session.zig");
const Entry = session_mod.SessionEntry;

pub const Preferences = struct {
    cache_misses: bool = false,
    compaction_costs: bool = false,
};

pub const compaction_note = "Compaction ran locally; no model request was made for it.";

pub const CacheDrop = struct { previous: u64, current: u64 };
const Sample = struct { reads: u64, total_prompt: u128 };

fn sample(entry: *const Entry) ?Sample {
    if (entry.is_error or entry.kind != .message or entry.context_reset or
        !std.mem.eql(u8, entry.role, "assistant")) return null;
    const usage = entry.usage orelse return null;
    // Zero is also our decoder's fallback for omitted counters. A strictly
    // positive count is evidence of a metric, not a guess about missing use.
    if (usage.cacheRead == 0) return null;
    // The three independently admitted counters can exceed u64 in aggregate.
    return .{
        .reads = usage.cacheRead,
        .total_prompt = @as(u128, usage.input) + usage.cacheRead + usage.cacheWrite,
    };
}

fn same(a: ?[]const u8, b: ?[]const u8) bool {
    return std.mem.eql(u8, a orelse return false, b orelse return false);
}

fn compare(prior: Sample, current: Sample) ?CacheDrop {
    if (current.total_prompt < prior.total_prompt or prior.reads < 1024 or current.reads >= prior.reads) return null;
    const drop = prior.reads - current.reads;
    if (drop < 256 or drop < prior.reads / 4) return null;
    return .{ .previous = prior.reads, .current = current.reads };
}

/// Look only at the previous assistant record on this reply's own ancestry,
/// not a sibling, unrelated session, or pre-compaction context.
pub fn cacheDrop(session: *const session_mod.Session, current: *const Entry) ?CacheDrop {
    const actual = sample(current) orelse return null;
    var parent = current.parent_id;
    for (0..128) |_| {
        const prior = session.entry(parent orelse return null) orelse return null;
        if (prior.kind == .summary or prior.context_reset) return null;
        if (std.mem.eql(u8, prior.role, "assistant")) {
            if (!same(prior.provider, current.provider) or !same(prior.api, current.api) or
                !same(prior.model, current.model)) return null;
            return compare(sample(prior) orelse return null, actual);
        }
        parent = prior.parent_id;
    }
    return null;
}

test "cache receipts require meaningful comparable reported use and do not estimate cost" {
    const t = std.testing;
    const warm: Sample = .{ .reads = 1600, .total_prompt = 2600 };
    try t.expectEqual(CacheDrop{ .previous = 1600, .current = 384 }, compare(warm, .{ .reads = 384, .total_prompt = 2784 }).?);
    try t.expect(compare(warm, .{ .reads = 384, .total_prompt = 2000 }) == null);
    try t.expect(compare(warm, .{ .reads = 1400, .total_prompt = 2784 }) == null);
    try t.expect(compare(warm, .{ .reads = 1800, .total_prompt = 2784 }) == null);
    try t.expect(compare(.{ .reads = 800, .total_prompt = 2600 }, .{ .reads = 384, .total_prompt = 2784 }) == null);

    var entry: Entry = .{ .id = "m1", .parent_id = null, .role = "assistant", .content = "ignored" };
    try t.expect(sample(&entry) == null);
    entry.usage = .{ .input = 900, .cacheRead = 0 };
    try t.expect(sample(&entry) == null);
    entry.usage = .{ .input = 900, .cacheRead = 1280 };
    try t.expectEqual(@as(u128, 2180), sample(&entry).?.total_prompt);
    entry.context_reset = true;
    try t.expect(sample(&entry) == null);
}

test "cache receipts compare exact prompt totals above the u64 range" {
    const t = std.testing;
    // All components fit individually in the admitted nonnegative JSON integer range.
    const field_max: u64 = 9_223_372_036_854_775_807;
    const earlier: Entry = .{
        .id = "earlier",
        .parent_id = null,
        .role = "assistant",
        .content = "",
        .usage = .{ .input = field_max - 2048, .cacheRead = 8192, .cacheWrite = field_max },
    };
    var later: Entry = .{
        .id = "later",
        .parent_id = "earlier",
        .role = "assistant",
        .content = "",
        .usage = .{ .input = field_max - 2048, .cacheRead = 6144, .cacheWrite = field_max },
    };
    const warm = sample(&earlier).?;
    // Cache reads decreased enough, but so did the exact comparable prompt total.
    try t.expect(compare(warm, sample(&later).?) == null);
    later.usage = .{ .input = field_max, .cacheRead = 6144, .cacheWrite = field_max };
    // Restoring the exact total makes that same read decrease comparable again.
    try t.expectEqual(CacheDrop{ .previous = 8192, .current = 6144 }, compare(warm, sample(&later).?).?);
}
