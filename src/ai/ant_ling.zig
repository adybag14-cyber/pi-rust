const std = @import("std");

pub const provider_name = "ant-ling";
pub const credential_env = "ANT_LING_API_KEY";
pub const base_url = "https://api.ant-ling.com/v1";

pub const TextModel = enum {
    ling_3_2_flash,
    ling_3_2_air,

    pub fn id(self: TextModel) []const u8 {
        return switch (self) {
            .ling_3_2_flash => "Ling-3.2-flash",
            .ling_3_2_air => "Ling-3.2-air",
        };
    }

    pub fn fromId(id_bytes: []const u8) ?TextModel {
        for ([_]TextModel{ .ling_3_2_flash, .ling_3_2_air }) |candidate| {
            if (std.mem.eql(u8, id_bytes, candidate.id())) return candidate;
        }
        return null;
    }
};

pub fn validateDestination(base: []const u8, model: []const u8) !TextModel {
    if (!std.mem.eql(u8, base, base_url)) return error.AntLingRequiresCanonicalEndpoint;
    return TextModel.fromId(model) orelse error.UnknownAntLingTextModel;
}

pub fn validateBearer(value: []const u8) !void {
    if (value.len == 0) return error.EmptyApiKey;
    for (value) |c| {
        if (c <= 0x20 or c >= 0x7f) return error.InvalidHeader;
    }
}

test "Ant Ling native policy admits only the documented two exact text model presets" {
    const t = std.testing;
    try t.expectEqualStrings("ant-ling", provider_name);
    try t.expectEqualStrings("ANT_LING_API_KEY", credential_env);
    for ([_]TextModel{ .ling_3_2_flash, .ling_3_2_air }) |model| {
        try t.expectEqual(model, try validateDestination(base_url, model.id()));
    }
    for ([_][]const u8{ "ling-3.2-flash", "Ling-3.1-flash", "Ling-3.2-flash:latest", "Ming-3.0-audio-flash", "fixture-model" }) |id|
        try t.expectError(error.UnknownAntLingTextModel, validateDestination(base_url, id));
    for ([_][]const u8{ "https://api.ant-ling.com/v1/chat/completions", "https://api.ant-ling.com/v1?fixture=1", "http://127.0.0.1/v1", "https://example.invalid/v1" }) |base|
        try t.expectError(error.AntLingRequiresCanonicalEndpoint, validateDestination(base, "Ling-3.2-air"));
    try validateBearer("test-key");
    try t.expectError(error.EmptyApiKey, validateBearer(""));
    try t.expectError(error.InvalidHeader, validateBearer("not a token"));
    try t.expectError(error.InvalidHeader, validateBearer("inert\r\nmarker"));
}
