const std = @import("std");
const live_state = @import("live_state.zig");
const models = @import("models.zig");

/// The interactive app alone consults an already selected, validated descriptor.
/// Null means retain the native prompt-guidance behavior.
pub fn mappedLevels(a: std.mem.Allocator, live: *const live_state.LiveState) !?[]const []const u8 {
    const id = live.model_display.* orelse return null;
    const provider = live.agent_cfg.provider orelse return null;
    const model = models.find(live.available, id) orelse return null;
    if (!std.mem.eql(u8, model.provider, provider) or !(model.reasoning orelse false)) return null;
    const map = model.thinkingLevelMap orelse return null;
    if (map != .object) return null;
    return model.supportedThinkingLevels(a);
}

pub fn canonical(levels: []const []const u8, input: []const u8) ?[]const u8 {
    for (levels) |level| {
        if (std.ascii.eqlIgnoreCase(level, input)) return level;
    }
    return null;
}

pub fn next(levels: []const []const u8, current: []const u8) ?[]const u8 {
    if (levels.len == 0) return null;
    for (levels, 0..) |level, i| {
        if (std.mem.eql(u8, level, current)) return levels[(i + 1) % levels.len];
    }
    return levels[0];
}

test "CMD local thinking selection uses the actual embedded GPT-5 descriptor" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const catalog = try models.Catalog.parse(a, null);
    const available = try catalog.providerModels(a, "openai");
    const descriptor = models.find(available, "gpt-5") orelse return error.TestMissingEmbeddedModel;
    try t.expectEqualStrings("openai", descriptor.provider);
    try t.expect(descriptor.reasoning orelse false);
    try t.expect(descriptor.thinkingLevelMap != null);

    var display: ?[]const u8 = "gpt-5";
    var display_owned = false;
    var system: ?[]u8 = null;
    var context: ?[]u8 = null;
    var cfg = @import("../agent/loop.zig").AgentConfig{
        .provider = "openai",
        .model = "gpt-5",
    };
    const live: live_state.LiveState = .{
        .gpa = a,
        .io = t.io,
        .cwd = ".",
        .agent_dir = null,
        .thinking = "off",
        .catalog = catalog,
        .available = available,
        .agent_cfg = &cfg,
        .owned_system = &system,
        .owned_context = &context,
        .model_display = &display,
        .model_display_owned = &display_owned,
    };
    const levels = (try mappedLevels(a, &live)) orelse return error.TestMissingEmbeddedThinkingMap;
    const expected = [_][]const u8{ "minimal", "low", "medium", "high" };
    try t.expectEqual(expected.len, levels.len);
    for (levels, expected) |actual, want| try t.expectEqualStrings(want, actual);
    try t.expectEqualStrings("low", canonical(levels, "LoW").?);
    try t.expect(canonical(levels, "off") == null);
    try t.expect(canonical(levels, "XHIGH") == null);
    var current = live.thinking.?;
    for ([_][]const u8{ "minimal", "low", "medium", "high", "minimal" }) |want| {
        current = next(levels, current) orelse return error.TestMissingEmbeddedThinkingLevel;
        try t.expectEqualStrings(want, current);
    }
    // The selector itself never silently changes the held startup guidance.
    try t.expectEqualStrings("off", live.thinking.?);
    try t.expect(system == null and context == null and !display_owned);
}
