//! Provider catalog and API key resolution from environment.
const std = @import("std");
const config = @import("../config.zig");
const ant_ling = @import("ant_ling.zig");

pub const AmbientCredentialNames = struct {
    primary: []const u8,
    legacy_environment: []const []const u8 = &.{},
};

pub const CredentialNames = union(enum) {
    ambient: AmbientCredentialNames,
    named_environment_only: []const u8,
    none,

    pub fn profileName(self: CredentialNames) ?[]const u8 {
        return switch (self) {
            .ambient => |names| names.primary,
            .named_environment_only, .none => null,
        };
    }
};

pub const Provider = enum {
    openai,
    anthropic,
    google,
    mock,
    deepseek,
    cerebras,
    nvidia,
    openrouter,
    xai,
    huggingface,
    fireworks,
    together,
    vercel_ai_gateway,
    opencode,
    xiaomi,
    baseten,
    minimax,
    ant_ling,

    pub fn fromString(s: []const u8) ?Provider {
        if (std.mem.eql(u8, s, "openai")) return .openai;
        if (std.mem.eql(u8, s, "anthropic")) return .anthropic;
        if (std.mem.eql(u8, s, "google") or std.mem.eql(u8, s, "gemini")) return .google;
        if (std.mem.eql(u8, s, "deepseek")) return .deepseek;
        if (std.mem.eql(u8, s, "cerebras")) return .cerebras;
        if (std.mem.eql(u8, s, "nvidia")) return .nvidia;
        if (std.mem.eql(u8, s, "openrouter")) return .openrouter;
        if (std.mem.eql(u8, s, "xai")) return .xai;
        if (std.mem.eql(u8, s, "huggingface")) return .huggingface;
        if (std.mem.eql(u8, s, "fireworks")) return .fireworks;
        if (std.mem.eql(u8, s, "together")) return .together;
        if (std.mem.eql(u8, s, "vercel-ai-gateway")) return .vercel_ai_gateway;
        if (std.mem.eql(u8, s, "opencode")) return .opencode;
        if (std.mem.eql(u8, s, "xiaomi")) return .xiaomi;
        if (std.mem.eql(u8, s, "baseten")) return .baseten;
        if (std.mem.eql(u8, s, "minimax")) return .minimax;
        if (std.mem.eql(u8, s, ant_ling.provider_name)) return .ant_ling;
        if (std.mem.eql(u8, s, "mock")) return .mock;
        return null;
    }

    pub fn name(self: Provider) []const u8 {
        return switch (self) {
            .openai => "openai",
            .anthropic => "anthropic",
            .google => "google",
            .deepseek => "deepseek",
            .cerebras => "cerebras",
            .nvidia => "nvidia",
            .openrouter => "openrouter",
            .xai => "xai",
            .huggingface => "huggingface",
            .fireworks => "fireworks",
            .together => "together",
            .vercel_ai_gateway => "vercel-ai-gateway",
            .opencode => "opencode",
            .xiaomi => "xiaomi",
            .baseten => "baseten",
            .minimax => "minimax",
            .ant_ling => ant_ling.provider_name,
            .mock => "mock",
        };
    }

    pub fn credentialNames(self: Provider) CredentialNames {
        return switch (self) {
            .openai => .{ .ambient = .{ .primary = config.ENV_OPENAI_KEY } },
            .anthropic => .{ .ambient = .{ .primary = config.ENV_ANTHROPIC_KEY } },
            .google => .{ .ambient = .{ .primary = config.ENV_GOOGLE_KEY, .legacy_environment = &.{config.ENV_GEMINI_KEY} } },
            .deepseek => .{ .ambient = .{ .primary = config.ENV_DEEPSEEK_KEY } },
            .cerebras => .{ .ambient = .{ .primary = config.ENV_CEREBRAS_KEY } },
            .nvidia => .{ .ambient = .{ .primary = config.ENV_NVIDIA_KEY } },
            .openrouter => .{ .ambient = .{ .primary = config.ENV_OPENROUTER_KEY } },
            .xai => .{ .ambient = .{ .primary = config.ENV_XAI_KEY } },
            .huggingface => .{ .ambient = .{ .primary = config.ENV_HF_TOKEN } },
            .fireworks => .{ .ambient = .{ .primary = config.ENV_FIREWORKS_KEY } },
            .together => .{ .ambient = .{ .primary = config.ENV_TOGETHER_KEY } },
            .vercel_ai_gateway => .{ .ambient = .{ .primary = config.ENV_AI_GATEWAY_KEY } },
            .opencode => .{ .ambient = .{ .primary = config.ENV_OPENCODE_KEY } },
            .xiaomi => .{ .ambient = .{ .primary = config.ENV_XIAOMI_KEY } },
            .baseten => .{ .ambient = .{ .primary = config.ENV_BASETEN_KEY } },
            .minimax => .{ .ambient = .{ .primary = config.ENV_MINIMAX_KEY } },
            .ant_ling => .{ .named_environment_only = ant_ling.credential_env },
            .mock => .none,
        };
    }

    /// Text-only first-party routes use their own credential policy.
    /// This does not describe generic custom endpoints.
    pub fn scopedTextChat(self: Provider) bool {
        return switch (self) {
            .deepseek, .cerebras, .nvidia, .openrouter, .huggingface, .fireworks, .together, .vercel_ai_gateway, .opencode, .xiaomi, .baseten, .minimax, .ant_ling => true,
            else => false,
        };
    }

    pub fn scopedTextResponses(self: Provider) bool {
        return self == .xai;
    }

    pub fn scopedText(self: Provider) bool {
        return self.scopedTextChat() or self.scopedTextResponses();
    }
};

pub const ModelInfo = struct {
    provider: Provider,
    id: []const u8,
    display: []const u8,
};

pub const ant_ling_models = [_]ModelInfo{
    .{ .provider = .ant_ling, .id = ant_ling.TextModel.ling_3_2_flash.id(), .display = "Ling 3.2 Flash (Ant Ling text route)" },
    .{ .provider = .ant_ling, .id = ant_ling.TextModel.ling_3_2_air.id(), .display = "Ling 3.2 Air (Ant Ling text route)" },
};

/// Built-in presets are not a claim of API entitlement. Additional custom IDs
/// are accepted. Keep legacy defaults, rather than changing users' spend.
pub const known_models = [_]ModelInfo{
    .{ .provider = .openai, .id = "gpt-6.3-astra", .display = "GPT-6.3 Astra" },
    .{ .provider = .openai, .id = "gpt-6.2-sol", .display = "GPT-6.2 Sol" },
    .{ .provider = .openai, .id = "gpt-6.1-terra", .display = "GPT-6.1 Terra" },
    .{ .provider = .anthropic, .id = "claude-opus-5-5", .display = "Claude Opus 5.5" },
    .{ .provider = .anthropic, .id = "claude-sonnet-5-5", .display = "Claude Sonnet 5.5" },
    .{ .provider = .anthropic, .id = "claude-haiku-5-5", .display = "Claude Haiku 5.5" },
    .{ .provider = .anthropic, .id = "claude-fable-5-2", .display = "Claude Fable 5.2" },
    .{ .provider = .google, .id = "gemini-4-argon", .display = "Gemini 4 Argon" },
    .{ .provider = .google, .id = "gemini-flash-latest", .display = "Gemini Flash (latest)" },
    .{ .provider = .google, .id = "gemini-flash-lite-latest", .display = "Gemini Flash Lite (latest)" },
    .{ .provider = .openai, .id = "gpt-4o-mini", .display = "OpenAI GPT-4o mini" },
    .{ .provider = .openai, .id = "gpt-4o", .display = "OpenAI GPT-4o" },
    .{ .provider = .openai, .id = "gpt-4.1-mini", .display = "OpenAI GPT-4.1 mini" },
    .{ .provider = .anthropic, .id = "claude-sonnet-4-20250514", .display = "Anthropic Claude Sonnet 4" },
    .{ .provider = .anthropic, .id = "claude-3-5-haiku-latest", .display = "Anthropic Claude 3.5 Haiku" },
    .{ .provider = .google, .id = "gemini-2.0-flash", .display = "Google Gemini 2.0 Flash" },
    .{ .provider = .google, .id = "gemini-1.5-pro", .display = "Google Gemini 1.5 Pro" },
    .{ .provider = .mock, .id = "mock", .display = "Mock (scripted)" },
    .{ .provider = .deepseek, .id = "deepseek-flash", .display = "DeepSeek Flash" },
    .{ .provider = .deepseek, .id = "deepseek-v4-pro", .display = "DeepSeek V4 Pro" },
    .{ .provider = .cerebras, .id = "gpt-oss-120b", .display = "GPT-OSS 120B (Cerebras text route)" },
    .{ .provider = .nvidia, .id = "meta/llama-3.1-8b-instruct", .display = "Llama 3.1 8B (NVIDIA NIM text route)" },
    .{ .provider = .openrouter, .id = "openai/gpt-oss-20b", .display = "GPT-OSS 20B (OpenRouter text route)" },
    .{ .provider = .xai, .id = "grok-4.7", .display = "Grok 4.7 (xAI text Responses route)" },
    .{ .provider = .huggingface, .id = "zai-org/GLM-5.3", .display = "GLM 5.3 (Hugging Face text route)" },
    .{ .provider = .fireworks, .id = "accounts/fireworks/models/glm-5p3-flash", .display = "GLM 5.3 Flash (Fireworks text route)" },
    .{ .provider = .together, .id = "meta-models/Muse-Glimmer-30B", .display = "Muse Glimmer 30B (Together text route)" },
    .{ .provider = .huggingface, .id = "google/gemma-4-31B-it:cerebras", .display = "Gemma 4 31B (Hugging Face routed text)" },
    .{ .provider = .vercel_ai_gateway, .id = "anthropic/claude-sonnet-5", .display = "Claude Sonnet 5 (Vercel AI Gateway text route)" },
    .{ .provider = .opencode, .id = "glm-5.3", .display = "GLM 5.3 (OpenCode Console text route)" },
    .{ .provider = .xiaomi, .id = "mimo-v2.6-pro", .display = "MiMo V2.6 Pro (Xiaomi pay-as-you-go text route)" },
    .{ .provider = .xiaomi, .id = "mimo-v2.6-flash", .display = "MiMo V2.6 Flash (Xiaomi pay-as-you-go text route)" },
    .{ .provider = .baseten, .id = "openai/gpt-oss-120b", .display = "GPT-OSS 120B (Baseten text route)" },
    .{ .provider = .baseten, .id = "meta-models/muse-spark-open", .display = "Muse Spark Open (Baseten text route)" },
    .{ .provider = .minimax, .id = "MiniMax-M4", .display = "MiniMax M4 (Global text route)" },
    .{ .provider = .minimax, .id = "MiniMax-M3.1-Flash", .display = "MiniMax M3.1 Flash (Global text route)" },
} ++ ant_ling_models;

/// Resolve API key for a provider from explicit key or environment.
pub fn resolveApiKey(provider: Provider, explicit: ?[]const u8, environ: *const std.process.Environ.Map) ?[]const u8 {
    if (explicit) |key| return key;
    const names = provider.credentialNames();
    switch (names) {
        .named_environment_only => return null,
        else => {},
    }
    if (!provider.scopedText()) if (environ.get(config.ENV_API_KEY)) |key| return key;
    return ambientCredential(names, environ);
}

fn ambientCredential(credential: CredentialNames, environ: *const std.process.Environ.Map) ?[]const u8 {
    const names = switch (credential) {
        .ambient => |names| names,
        .named_environment_only, .none => return null,
    };
    if (environ.get(names.primary)) |key| return key;
    for (names.legacy_environment) |name| {
        if (environ.get(name)) |key| return key;
    }
    return null;
}

pub fn resolveProvider(explicit: ?[]const u8, environ: *const std.process.Environ.Map) Provider {
    if (explicit) |p| {
        if (Provider.fromString(p)) |prov| return prov;
    }
    if (environ.get(config.ENV_PROVIDER)) |p| {
        if (Provider.fromString(p)) |prov| {
            switch (prov.credentialNames()) {
                .named_environment_only => {},
                else => return prov,
            }
        }
    }
    for ([_]Provider{ .openai, .anthropic, .google }) |candidate| {
        if (ambientCredential(candidate.credentialNames(), environ) != null) return candidate;
    }
    return .openai;
}

pub fn requireXiaomiPaygoKey(key: []const u8) !void {
    if (std.mem.startsWith(u8, key, "tp-") or std.mem.startsWith(u8, key, "ttp-")) return error.XiaomiTokenPlanKeyRequiresOwnRoute;
}

pub fn defaultModel(provider: Provider) []const u8 {
    return switch (provider) {
        .openai => "gpt-4o-mini",
        .anthropic => "claude-sonnet-4-20250514",
        .google => "gemini-2.0-flash",
        .deepseek => "deepseek-flash",
        .cerebras => "gpt-oss-120b",
        .nvidia => "meta/llama-3.1-8b-instruct",
        .openrouter => "openai/gpt-oss-20b",
        .xai => "grok-4.7",
        .huggingface => "zai-org/GLM-5.3",
        .fireworks => "accounts/fireworks/models/glm-5p3-flash",
        .together => "meta-models/Muse-Glimmer-30B",
        .vercel_ai_gateway => "anthropic/claude-sonnet-5",
        .opencode => "glm-5.3",
        .xiaomi => "mimo-v2.6-pro",
        .baseten => "openai/gpt-oss-120b",
        .minimax => "MiniMax-M4",
        .ant_ling => ant_ling.TextModel.ling_3_2_flash.id(),
        .mock => "mock",
    };
}

pub fn defaultBaseUrl(provider: Provider) []const u8 {
    return switch (provider) {
        .openai => "https://api.openai.com/v1",
        .anthropic => "https://api.anthropic.com",
        .google => "https://generativelanguage.googleapis.com/v1beta",
        .deepseek => "https://api.deepseek.com",
        .cerebras => "https://api.cerebras.ai/v1",
        .nvidia => "https://integrate.api.nvidia.com/v1",
        .openrouter => "https://openrouter.ai/api/v1",
        .xai => "https://api.x.ai/v1",
        .huggingface => "https://router.huggingface.co/v1",
        .fireworks => "https://api.fireworks.ai/inference/v1",
        .together => "https://api.together.ai/v1",
        .vercel_ai_gateway => "https://ai-gateway.vercel.sh/v1",
        .opencode => "https://opencode.ai/inference/openai/v1",
        .xiaomi => "https://api.xiaomimimo.com/v1",
        .baseten => "https://inference.baseten.co/v1",
        .minimax => "https://api.minimax.io/v1",
        .ant_ling => ant_ling.base_url,
        .mock => "",
    };
}

test "provider from string" {
    try std.testing.expect(Provider.fromString("openai").? == .openai);
    try std.testing.expect(Provider.fromString("gemini").? == .google);
    try std.testing.expect(Provider.fromString("nope") == null);
}

test "DeepSeek requires its own ambient key without selecting itself by presence" {
    const t = std.testing;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put(config.ENV_API_KEY, "unrelated generic key marker");
    try env.put(config.ENV_OPENAI_KEY, "unrelated OpenAI key marker");
    try t.expect(resolveApiKey(.deepseek, null, &env) == null);
    try env.put(config.ENV_DEEPSEEK_KEY, "isolated DeepSeek marker");
    try t.expectEqualStrings("isolated DeepSeek marker", resolveApiKey(.deepseek, null, &env).?);
    try t.expectEqualStrings("explicit", resolveApiKey(.deepseek, "explicit", &env).?);
    try t.expectEqual(Provider.openai, resolveProvider(null, &env));
    var only = std.process.Environ.Map.init(t.allocator);
    defer only.deinit();
    try only.put(config.ENV_DEEPSEEK_KEY, "isolated DeepSeek marker");
    try t.expectEqual(Provider.openai, resolveProvider(null, &only));
    try t.expectEqualStrings("https://api.deepseek.com", defaultBaseUrl(.deepseek));
}

test "resolveApiKey prefers explicit" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    const k = resolveApiKey(.openai, "sk-test", &env);
    try std.testing.expectEqualStrings("sk-test", k.?);
}

test "scoped Cerebras and NVIDIA text routes use only their corresponding ambient key" {
    const t = std.testing;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put(config.ENV_API_KEY, "dummy");
    try env.put(config.ENV_OPENAI_KEY, "NOT-A-KEY");
    try t.expectEqual(Provider.openai, resolveProvider(null, &env));
    try t.expect(resolveApiKey(.cerebras, null, &env) == null);
    try t.expect(resolveApiKey(.nvidia, null, &env) == null);
    try env.put(config.ENV_NVIDIA_KEY, "NOT-A-KEY");
    try t.expectEqualStrings("NOT-A-KEY", resolveApiKey(.nvidia, null, &env).?);
    try t.expect(resolveApiKey(.cerebras, null, &env) == null);
    try env.put(config.ENV_CEREBRAS_KEY, "dummy");
    try t.expectEqualStrings("dummy", resolveApiKey(.cerebras, null, &env).?);
    try t.expectEqualStrings("https://api.cerebras.ai/v1", defaultBaseUrl(.cerebras));
    try t.expectEqualStrings("https://integrate.api.nvidia.com/v1", defaultBaseUrl(.nvidia));
}

test "OpenRouter and xAI use isolated keys and never implicitly select themselves" {
    const t = std.testing;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put(config.ENV_API_KEY, "generic-test-marker");
    try env.put(config.ENV_OPENAI_KEY, "other-test-marker");
    try t.expect(resolveApiKey(.openrouter, null, &env) == null);
    try t.expect(resolveApiKey(.xai, null, &env) == null);
    try env.put(config.ENV_OPENROUTER_KEY, "openrouter-test-marker");
    try t.expect(resolveApiKey(.xai, null, &env) == null);
    try env.put(config.ENV_XAI_KEY, "xai-test-marker");
    try t.expectEqualStrings("openrouter-test-marker", resolveApiKey(.openrouter, null, &env).?);
    try t.expectEqualStrings("xai-test-marker", resolveApiKey(.xai, null, &env).?);
    try t.expectEqualStrings("explicit-test-marker", resolveApiKey(.xai, "explicit-test-marker", &env).?);
    try t.expectEqual(Provider.openai, resolveProvider(null, &env));
    try t.expect(Provider.openrouter.scopedTextChat() and !Provider.openrouter.scopedTextResponses());
    try t.expect(Provider.xai.scopedTextResponses() and !Provider.xai.scopedTextChat());
    try t.expectEqualStrings("https://openrouter.ai/api/v1", defaultBaseUrl(.openrouter));
    try t.expectEqualStrings("https://api.x.ai/v1", defaultBaseUrl(.xai));
}

test "additional text routers never use generic credentials or select an ambient provider" {
    const t = std.testing;
    const spec = struct { provider: Provider, key: []const u8, base: []const u8 };
    const routes = [_]spec{
        .{ .provider = .huggingface, .key = config.ENV_HF_TOKEN, .base = "https://router.huggingface.co/v1" },
        .{ .provider = .fireworks, .key = config.ENV_FIREWORKS_KEY, .base = "https://api.fireworks.ai/inference/v1" },
        .{ .provider = .together, .key = config.ENV_TOGETHER_KEY, .base = "https://api.together.ai/v1" },
    };
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put(config.ENV_API_KEY, "unrelated mock value");
    try env.put(config.ENV_OPENAI_KEY, "unrelated OpenAI mock value");
    for (routes) |route| {
        try t.expectEqual(route.provider, Provider.fromString(route.provider.name()).?);
        try t.expect(route.provider.scopedTextChat() and !route.provider.scopedTextResponses());
        try t.expectEqualStrings(route.base, defaultBaseUrl(route.provider));
        try t.expect(resolveApiKey(route.provider, null, &env) == null);
        try env.put(route.key, "NOT-A-KEY");
        try t.expectEqualStrings("NOT-A-KEY", resolveApiKey(route.provider, null, &env).?);
        try t.expectEqualStrings("test-key", resolveApiKey(route.provider, "test-key", &env).?);
        for (routes) |other| {
            if (other.provider != route.provider) try t.expect(resolveApiKey(other.provider, null, &env) == null);
        }
        _ = env.swapRemove(route.key);

        var only = std.process.Environ.Map.init(t.allocator);
        defer only.deinit();
        try only.put(route.key, "NOT-A-KEY");
        try t.expectEqual(Provider.openai, resolveProvider(null, &only));
    }
}

test "explicit gateway and Console text routes keep their keys and avoid subscription fallback" {
    const t = std.testing;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put(config.ENV_API_KEY, "unrelated mock value");
    try env.put("VERCEL_OIDC_TOKEN", "unrelated mock identity");
    try t.expect(resolveApiKey(.vercel_ai_gateway, null, &env) == null);
    try t.expect(resolveApiKey(.opencode, null, &env) == null);
    try env.put(config.ENV_AI_GATEWAY_KEY, "NOT-A-KEY");
    try t.expectEqualStrings("NOT-A-KEY", resolveApiKey(.vercel_ai_gateway, null, &env).?);
    try t.expect(resolveApiKey(.opencode, null, &env) == null);
    _ = env.swapRemove(config.ENV_AI_GATEWAY_KEY);
    try env.put(config.ENV_OPENCODE_KEY, "test-key");
    try t.expectEqualStrings("test-key", resolveApiKey(.opencode, null, &env).?);
    try t.expect(resolveApiKey(.vercel_ai_gateway, null, &env) == null);
    try t.expectEqual(Provider.openai, resolveProvider(null, &env));
    try t.expectEqual(Provider.vercel_ai_gateway, Provider.fromString("vercel-ai-gateway").?);
    try t.expectEqual(Provider.opencode, Provider.fromString("opencode").?);
    try t.expect(Provider.fromString("opencode-go") == null);
    try t.expectEqualStrings("https://ai-gateway.vercel.sh/v1", defaultBaseUrl(.vercel_ai_gateway));
    try t.expectEqualStrings("https://opencode.ai/inference/openai/v1", defaultBaseUrl(.opencode));
}

test "Xiaomi pay-as-you-go does not select or use a Token Plan credential" {
    const t = std.testing;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put(config.ENV_API_KEY, "unrelated mock value");
    for ([_][]const u8{ "XIAOMI_TOKEN_PLAN_CN_API_KEY", "XIAOMI_TOKEN_PLAN_AMS_API_KEY", "XIAOMI_TOKEN_PLAN_SGP_API_KEY" }) |key| {
        try env.put(key, "NOT-A-KEY");
    }
    try t.expect(resolveApiKey(.xiaomi, null, &env) == null);
    try env.put(config.ENV_XIAOMI_KEY, "test-key");
    try t.expectEqualStrings("test-key", resolveApiKey(.xiaomi, null, &env).?);
    try t.expectEqual(Provider.openai, resolveProvider(null, &env));
    try t.expect(Provider.xiaomi.scopedTextChat());
    try t.expectEqualStrings("https://api.xiaomimimo.com/v1", defaultBaseUrl(.xiaomi));
    try t.expectError(error.XiaomiTokenPlanKeyRequiresOwnRoute, requireXiaomiPaygoKey("tp-inert"));
    try t.expectError(error.XiaomiTokenPlanKeyRequiresOwnRoute, requireXiaomiPaygoKey("ttp-inert"));
    try requireXiaomiPaygoKey("test-key");
}

test "Baseten Model API accepts only its scoped key and is not selected by an ambient credential" {
    const t = std.testing;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put(config.ENV_API_KEY, "unrelated mock value");
    try env.put(config.ENV_XIAOMI_KEY, "unrelated provider mock value");
    try t.expect(resolveApiKey(.baseten, null, &env) == null);
    try env.put(config.ENV_BASETEN_KEY, "NOT-A-KEY");
    try t.expectEqualStrings("NOT-A-KEY", resolveApiKey(.baseten, null, &env).?);
    try t.expectEqualStrings("test-key", resolveApiKey(.baseten, "test-key", &env).?);
    try t.expectEqual(Provider.openai, resolveProvider(null, &env));
    try t.expect(Provider.baseten.scopedTextChat() and !Provider.baseten.scopedTextResponses());
    try t.expectEqualStrings("https://inference.baseten.co/v1", defaultBaseUrl(.baseten));
}

test "MiniMax Global text credentials are not accepted from its other region" {
    const t = std.testing;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put(config.ENV_API_KEY, "unrelated mock value");
    try env.put("MINIMAX_CN_API_KEY", "unrelated region mock value");
    try t.expect(resolveApiKey(.minimax, null, &env) == null);
    try env.put(config.ENV_MINIMAX_KEY, "NOT-A-KEY");
    try t.expectEqualStrings("NOT-A-KEY", resolveApiKey(.minimax, null, &env).?);
    try t.expectEqualStrings("test-key", resolveApiKey(.minimax, "test-key", &env).?);
    try t.expectEqual(Provider.openai, resolveProvider(null, &env));
    try t.expect(Provider.minimax.scopedTextChat() and !Provider.minimax.scopedTextResponses());
    try t.expectEqualStrings("https://api.minimax.io/v1", defaultBaseUrl(.minimax));
}

test "native Ant Ling never selects or reads its credential from ambient state" {
    const t = std.testing;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put(config.ENV_ANT_LING_KEY, "fixture-ant-ling-marker");
    try env.put(config.ENV_API_KEY, "fixture-generic");
    try env.put(config.ENV_OPENAI_KEY, "fixture-openai");
    try env.put(config.ENV_PROVIDER, "ant-ling");
    try t.expectEqual(Provider.openai, resolveProvider(null, &env));
    try t.expectEqual(Provider.ant_ling, resolveProvider("ant-ling", &env));
    try t.expect(Provider.fromString("ANT-LING") == null);
    try t.expect(resolveApiKey(.ant_ling, null, &env) == null);
    try t.expectEqualStrings("fixture-generic", resolveApiKey(.openai, null, &env).?);
    try t.expectEqualStrings("Ling-3.2-flash", defaultModel(.ant_ling));
    try t.expectEqualStrings(ant_ling.base_url, defaultBaseUrl(.ant_ling));
}

test "provider credential policy table preserves the sixteen established canonical names" {
    const t = std.testing;
    const expected = [_]struct {
        provider: Provider,
        primary: ?[]const u8,
        legacy: ?[]const u8 = null,
        named_only: bool = false,
    }{
        .{ .provider = .openai, .primary = "OPENAI_API_KEY" },
        .{ .provider = .anthropic, .primary = "ANTHROPIC_API_KEY" },
        .{ .provider = .google, .primary = "GOOGLE_API_KEY", .legacy = "GEMINI_API_KEY" },
        .{ .provider = .mock, .primary = null },
        .{ .provider = .deepseek, .primary = "DEEPSEEK_API_KEY" },
        .{ .provider = .cerebras, .primary = "CEREBRAS_API_KEY" },
        .{ .provider = .nvidia, .primary = "NVIDIA_API_KEY" },
        .{ .provider = .openrouter, .primary = "OPENROUTER_API_KEY" },
        .{ .provider = .xai, .primary = "XAI_API_KEY" },
        .{ .provider = .huggingface, .primary = "HF_TOKEN" },
        .{ .provider = .fireworks, .primary = "FIREWORKS_API_KEY" },
        .{ .provider = .together, .primary = "TOGETHER_API_KEY" },
        .{ .provider = .vercel_ai_gateway, .primary = "AI_GATEWAY_API_KEY" },
        .{ .provider = .opencode, .primary = "OPENCODE_API_KEY" },
        .{ .provider = .xiaomi, .primary = "XIAOMI_API_KEY" },
        .{ .provider = .baseten, .primary = "BASETEN_API_KEY" },
        .{ .provider = .minimax, .primary = "MINIMAX_API_KEY" },
        .{ .provider = .ant_ling, .primary = "ANT_LING_API_KEY", .named_only = true },
    };
    try t.expectEqual(std.meta.fields(Provider).len, expected.len);
    var used: std.StringHashMap(void) = .init(t.allocator);
    defer used.deinit();
    for (expected, 0..) |row, i| {
        for (expected[0..i]) |prior| try t.expect(prior.provider != row.provider);
        try t.expectEqual(row.provider, Provider.fromString(row.provider.name()).?);
        const policy = row.provider.credentialNames();
        const canonical: ?[]const u8 = switch (policy) {
            .ambient => |names| declared: {
                try t.expect(!row.named_only);
                try t.expectEqualStrings(row.primary.?, policy.profileName().?);
                if (row.legacy) |alias| {
                    try t.expectEqual(@as(usize, 1), names.legacy_environment.len);
                    try t.expectEqualStrings(alias, names.legacy_environment[0]);
                    try t.expect(!(try used.getOrPut(alias)).found_existing);
                    try t.expect(!std.mem.eql(u8, alias, config.ENV_API_KEY));
                } else try t.expectEqual(@as(usize, 0), names.legacy_environment.len);
                var env = std.process.Environ.Map.init(t.allocator);
                defer env.deinit();
                try env.put(names.primary, "sentinel-native");
                try t.expect(std.mem.eql(u8, resolveApiKey(row.provider, null, &env).?, "sentinel-native"));
                if (row.provider.scopedText()) {
                    try t.expectEqual(Provider.openai, resolveProvider(null, &env));
                    try env.put(config.ENV_API_KEY, "sentinel-generic");
                    try t.expect(std.mem.eql(u8, resolveApiKey(row.provider, null, &env).?, "sentinel-native"));
                    _ = env.swapRemove(names.primary);
                    try t.expect(resolveApiKey(row.provider, null, &env) == null);
                }
                break :declared names.primary;
            },
            .named_environment_only => |name| declared: {
                try t.expect(row.named_only and row.legacy == null);
                try t.expect(policy.profileName() == null);
                break :declared name;
            },
            .none => declared: {
                try t.expect(!row.named_only and row.legacy == null);
                try t.expect(policy.profileName() == null);
                break :declared null;
            },
        };
        if (row.primary) |expected_name| {
            try t.expectEqualStrings(expected_name, canonical.?);
            try t.expect(!(try used.getOrPut(canonical.?)).found_existing);
            try t.expect(!std.mem.eql(u8, canonical.?, config.ENV_API_KEY));
        } else try t.expect(canonical == null);
    }
}

test "typed registry preserves explicit, generic, empty primary and Google legacy precedence" {
    const t = std.testing;
    const eq = std.mem.eql;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("GEMINI_API_KEY", "sentinel-legacy");
    try t.expect(eq(u8, resolveApiKey(.google, null, &env).?, "sentinel-legacy"));
    try t.expectEqual(Provider.google, resolveProvider(null, &env));
    try env.put("GOOGLE_API_KEY", "sentinel-primary");
    try t.expect(eq(u8, resolveApiKey(.google, null, &env).?, "sentinel-primary"));
    try env.put("GOOGLE_API_KEY", "");
    try t.expectEqual(@as(usize, 0), resolveApiKey(.google, null, &env).?.len);
    try t.expectEqual(Provider.google, resolveProvider(null, &env));
    try env.put("PI_API_KEY", "sentinel-generic");
    for ([_]Provider{ .openai, .anthropic, .google, .mock }) |provider| {
        try t.expect(eq(u8, resolveApiKey(provider, null, &env).?, "sentinel-generic"));
        try t.expect(eq(u8, resolveApiKey(provider, "sentinel-explicit", &env).?, "sentinel-explicit"));
    }
    try t.expectEqual(Provider.google, resolveProvider(null, &env));
    try env.put("ANTHROPIC_API_KEY", "sentinel-anthropic");
    try t.expectEqual(Provider.anthropic, resolveProvider(null, &env));
    try env.put("OPENAI_API_KEY", "");
    try t.expectEqual(Provider.openai, resolveProvider(null, &env));
    try env.put(config.ENV_PROVIDER, "xai");
    try t.expectEqual(Provider.xai, resolveProvider("unknown-provider-fixture", &env));
    try t.expectEqual(Provider.google, resolveProvider("gemini", &env));
    _ = env.swapRemove("PI_API_KEY");
    try t.expect(resolveApiKey(.mock, null, &env) == null);
}

test "Ant Ling credential provenance cannot enter ambient lookup or profile mapping" {
    const t = std.testing;
    const policy = Provider.ant_ling.credentialNames();
    const name = switch (policy) {
        .named_environment_only => |name| name,
        else => return error.NamedEnvironmentPolicyRequired,
    };
    try t.expectEqualStrings("ANT_LING_API_KEY", name);
    try t.expect(policy.profileName() == null);
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put(name, "sentinel-ant-ling");
    try env.put(config.ENV_PROVIDER, "ant-ling");
    for ([_]Provider{ .openai, .google, .ant_ling }) |provider| try t.expect(resolveApiKey(provider, null, &env) == null);
    try t.expect(ambientCredential(policy, &env) == null);
    try env.put(config.ENV_API_KEY, "sentinel-generic");
    try env.put(config.ENV_ANTHROPIC_KEY, "sentinel-other");
    try t.expect(resolveApiKey(.ant_ling, null, &env) == null);
    try t.expectEqual(Provider.anthropic, resolveProvider(null, &env));
    try t.expectError(error.AntLingRequiresExplicitKeyVariable, ant_ling.explicitKey(&env, null, false));
    try t.expectError(error.AntLingRequiresExplicitKeyVariable, ant_ling.explicitKey(&env, config.ENV_ANTHROPIC_KEY, false));
    try t.expectError(error.AntLingRequiresExplicitKeyVariable, ant_ling.explicitKey(&env, null, true));
    const admitted = try ant_ling.explicitKey(&env, name, false);
    try t.expect(std.mem.eql(u8, resolveApiKey(.ant_ling, admitted, &env).?, "sentinel-ant-ling"));
}
