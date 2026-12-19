const std = @import("std");

pub const provider_name = "ant-ling";
pub const credential_env = @import("../config.zig").ENV_ANT_LING_KEY;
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

pub fn matchesName(value: []const u8) bool {
    return std.ascii.eqlIgnoreCase(value, provider_name);
}

pub fn explicitProvider(raw: ?[]const u8) !bool {
    const name = raw orelse return false;
    if (!matchesName(name)) return false;
    if (!std.mem.eql(u8, name, provider_name)) return error.AntLingProviderCaseMismatch;
    return true;
}

pub fn cliModel(raw: []const u8) !TextModel {
    const prefix = provider_name ++ "/";
    const id = if (std.mem.startsWith(u8, raw, prefix)) raw[prefix.len..] else raw;
    return TextModel.fromId(id) orelse error.UnknownAntLingTextModel;
}

pub const Launch = struct {
    offline: bool = false,
    endpoint_override: bool = false,
    tools_disabled: bool,
    tools_requested: bool = false,
    rpc_shell: bool = false,
    output_cap: bool = false,

    pub fn validate(self: Launch) !void {
        if (self.offline) return error.AntLingUnavailableOffline;
        if (self.endpoint_override) return error.AntLingRequiresCanonicalEndpoint;
        if (!self.tools_disabled or self.tools_requested or self.rpc_shell) return error.ProviderTextRequiresNoTools;
        if (self.output_cap) return error.AntLingTextOutputLimitUnavailable;
    }
};

pub fn explicitKey(environ: *const std.process.Environ.Map, key_env: ?[]const u8, inline_key: bool) ![]const u8 {
    if (inline_key or !std.mem.eql(u8, key_env orelse "", credential_env)) return error.AntLingRequiresExplicitKeyVariable;
    const value = environ.get(credential_env) orelse return error.MissingKeyVariable;
    try validateBearer(value);
    return value;
}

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

test "Ant Ling CLI admission keeps native selection case-sensitive and effect-free" {
    const t = std.testing;
    try t.expect(!try explicitProvider(null));
    try t.expect(!try explicitProvider("openai"));
    try t.expect(try explicitProvider("ant-ling"));
    try t.expectError(error.AntLingProviderCaseMismatch, explicitProvider("Ant-Ling"));
    try t.expectEqual(TextModel.ling_3_2_flash, try cliModel("Ling-3.2-flash"));
    try t.expectEqual(TextModel.ling_3_2_air, try cliModel("ant-ling/Ling-3.2-air"));
    for ([_][]const u8{ "Ant-Ling/Ling-3.2-air", "ling-3.2-air", "Ling-3.2-air:off", "legacy/Ling-3.2-air" }) |raw|
        try t.expectError(error.UnknownAntLingTextModel, cliModel(raw));
    try (Launch{ .tools_disabled = true }).validate();
    try t.expectError(error.AntLingUnavailableOffline, (Launch{ .tools_disabled = true, .offline = true }).validate());
    try t.expectError(error.AntLingRequiresCanonicalEndpoint, (Launch{ .tools_disabled = true, .endpoint_override = true }).validate());
    try t.expectError(error.ProviderTextRequiresNoTools, (Launch{ .tools_disabled = false }).validate());
    try t.expectError(error.ProviderTextRequiresNoTools, (Launch{ .tools_disabled = true, .tools_requested = true }).validate());
    try t.expectError(error.ProviderTextRequiresNoTools, (Launch{ .tools_disabled = true, .rpc_shell = true }).validate());
    try t.expectError(error.AntLingTextOutputLimitUnavailable, (Launch{ .tools_disabled = true, .output_cap = true }).validate());
}

test "Ant Ling only obtains its own key when the exact variable is named" {
    const t = std.testing;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("OPENAI_API_KEY", "fixture-other");
    try env.put("PI_API_KEY", "fixture-generic");
    try t.expectError(error.MissingKeyVariable, explicitKey(&env, credential_env, false));
    try env.put(credential_env, "fixture-ant-ling-marker");
    try t.expectError(error.AntLingRequiresExplicitKeyVariable, explicitKey(&env, null, false));
    try t.expectError(error.AntLingRequiresExplicitKeyVariable, explicitKey(&env, "OPENAI_API_KEY", false));
    try t.expectError(error.AntLingRequiresExplicitKeyVariable, explicitKey(&env, "PI_API_KEY", false));
    try t.expectError(error.AntLingRequiresExplicitKeyVariable, explicitKey(&env, "ant_ling_api_key", false));
    try t.expectError(error.AntLingRequiresExplicitKeyVariable, explicitKey(&env, null, true));
    try t.expectEqualStrings("fixture-ant-ling-marker", try explicitKey(&env, credential_env, false));
    try env.put(credential_env, "invalid token");
    try t.expectError(error.InvalidHeader, explicitKey(&env, credential_env, false));
}
