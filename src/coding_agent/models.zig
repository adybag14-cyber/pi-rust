//! Inert Pi-style provider descriptors and ordered same-provider model scopes.
//! All allocations have startup-arena lifetime. No key, header, command or
//! plugin from a catalog is read as executable configuration.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ai = @import("../ai/root.zig");
const pattern = @import("../agent/pattern.zig");
const resources = @import("resources.zig");

pub const Cost = ai.pricing.Rates;

/// Inert model descriptors. Snapshot rates describe the published catalog,
/// not a negotiated price or an observed usage record. Never include keys,
/// header values or custom endpoint URLs in public JSON responses.
pub const Model = struct {
    provider: []const u8,
    id: []const u8,
    name: []const u8,
    api: ?[]const u8 = null,
    input: ?[]const []const u8 = null,
    reasoning: ?bool = null,
    contextWindow: ?usize = null,
    maxTokens: ?usize = null,
    cost: ?Cost = null,
    catalogSource: ?[]const u8 = null,
    inputLimits: ?ai.transport.InputLimits = null,
    thinkingLevelMap: ?Value = null,
    rank: ?u16 = null,
    label: ?[]const u8 = null,

    pub fn searchItem(self: Model) @import("../tui/model_search.zig").Item {
        return .{
            .provider = self.provider,
            .id = self.id,
            .name = self.name,
            .label = self.label orelse "",
            .rank = self.rank orelse 0,
        };
    }

    /// Preserve Pi's distinction between an omitted level and an explicit
    /// null. Unknown model capability is not equivalent to "off only".
    pub fn supportedThinkingLevels(self: Model, a: Allocator) !?[]const []const u8 {
        if (!(self.reasoning orelse return null)) return &.{"off"};
        var levels: std.ArrayList([]const u8) = .empty;
        errdefer levels.deinit(a);
        for (resources.thinking_levels) |level| {
            const mapped = if (self.thinkingLevelMap) |map| map.object.get(level) else null;
            if (mapped) |value| {
                if (value == .null) continue;
            } else if (eq(level, "max") or eq(level, "xhigh")) continue;
            try levels.append(a, level);
        }
        return try levels.toOwnedSlice(a);
    }

    pub fn priceBook(self: Model) ?ai.pricing.PriceBook {
        const source = self.catalogSource orelse return null;
        return .{
            .rates = self.cost orelse return null,
            .source = if (eq(source, "local")) .local else if (eq(source, "@earendil-works/pi-ai@1.10.0")) .pi_ai_1_10_0 else return null,
        };
    }

    pub fn blocksImages(self: Model) bool {
        const input = self.input orelse return false;
        for (input) |kind| if (eq(kind, "image")) return false;
        return true;
    }

    fn validate(self: Model) !void {
        try validateId(self.id);
        if (!validLabel(self.name)) return error.InvalidModel;
        if (self.label) |note| {
            if (!validLabel(note)) return error.InvalidModelLabel;
            var it = (try std.unicode.Utf8View.init(note)).iterator();
            while (it.nextCodepoint()) |cp| switch (cp) {
                0x80...0x9f, 0x2028...0x202e, 0x2066...0x2069 => return error.InvalidModelLabel,
                else => {},
            };
        }
        for ([_]?usize{ self.contextWindow, self.maxTokens }) |limit| {
            if (limit) |n| if (n == 0 or n > 1_000_000_000) return error.InvalidModelLimit;
        }
        if (self.contextWindow) |ctx| {
            if ((self.maxTokens orelse 0) > ctx) return error.InvalidModelLimit;
        }
        if (self.input) |kinds| {
            if (kinds.len == 0 or kinds.len > 2) return error.InvalidModelInput;
            var text = false;
            var image = false;
            for (kinds) |kind| {
                if (!text and eq(kind, "text")) {
                    text = true;
                } else if (!image and eq(kind, "image")) {
                    image = true;
                } else return error.InvalidModelInput;
            }
            if (!text) return error.InvalidModelInput;
        }
        if (self.inputLimits) |limits| try limits.validate();
        if (self.thinkingLevelMap) |map| {
            if (map != .object) return error.InvalidThinkingMap;
            var it = map.object.iterator();
            while (it.next()) |pair| {
                _ = resources.thinkingLevel(pair.key_ptr.*) catch return error.InvalidThinkingMap;
                const target = pair.value_ptr.*;
                if (target == .null) continue;
                if (target != .string) return error.InvalidThinkingMap;
                if (std.ascii.eqlIgnoreCase(target.string, "none")) continue;
                for (resources.thinking_levels) |level| {
                    if (std.ascii.eqlIgnoreCase(target.string, level)) break;
                } else return error.InvalidThinkingMap;
            }
        }
        if (self.cost) |rates| try rates.validate();
    }

    fn custom(a: Allocator, endpoint: Endpoint, val: Value, id: []const u8, name: []const u8) !Model {
        // Search metadata cannot replace a model ID or affect routing.
        // Require a JSON integer rather than coercing a string or float.
        if (val.object.get("rank")) |number| {
            if (number != .null and (number != .integer or number.integer < 0 or number.integer > 65535))
                return error.InvalidModelRank;
        }
        const meta = try std.json.parseFromValueLeaky(struct {
            input: ?[]const []const u8 = null,
            reasoning: ?bool = null,
            contextWindow: ?usize = null,
            maxTokens: ?usize = null,
            cost: ?Cost = null,
            inputLimits: ?ai.transport.InputLimits = null,
            rank: ?u16 = null,
            label: ?[]const u8 = null,
        }, a, val, .{ .ignore_unknown_fields = true });
        const model = Model{
            .provider = endpoint.provider,
            .id = id,
            .name = name,
            .api = endpoint.api,
            .input = meta.input,
            .reasoning = meta.reasoning,
            .inputLimits = meta.inputLimits,
            .rank = meta.rank,
            .label = meta.label,
            .thinkingLevelMap = val.object.get("thinkingLevelMap"),
            .contextWindow = meta.contextWindow,
            .maxTokens = meta.maxTokens,
            .cost = meta.cost,
            .catalogSource = "local",
        };
        try model.validate();
        return model;
    }
};

pub fn blocksImages(models: []const Model, id: []const u8) bool {
    return if (find(models, id)) |m| m.blocksImages() else false;
}

pub const Endpoint = struct {
    provider: []const u8,
    base: []const u8,
    backend: ai.Provider,
    api: []const u8,
};

pub const Choice = struct {
    model: Model,
    thinking: ?[]const u8 = null,
};

pub const Reference = struct {
    id: []const u8,
    thinking: ?[]const u8 = null,
};

pub const max_models = 1024;
const max_id_len = 256;

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn validLabel(text: []const u8) bool {
    if (text.len == 0 or text.len > max_id_len) return false;
    for (text) |ch| if (ch < 0x20 or ch == 0x7f) return false;
    return true;
}

pub fn validateId(id: []const u8) !void {
    if (!validLabel(id) or std.mem.indexOfAny(u8, id, " ,*?\\") != null) return error.InvalidModel;
}

/// Unknown suffixes may be literal model tags, e.g. 'llama:8b'.
pub fn reference(text: []const u8) Reference {
    if (std.mem.lastIndexOfScalar(u8, text, ':')) |idx| {
        if (resources.thinkingLevel(text[idx + 1 ..])) |level| {
            return .{ .id = text[0..idx], .thinking = level };
        } else |_| {}
    }
    return .{ .id = text };
}

fn field(obj: Value, key: []const u8) ![]const u8 {
    if (obj != .object) return error.InvalidCatalog;
    const val = obj.object.get(key) orelse return error.InvalidCatalog;
    if (val != .string or !validLabel(val.string)) return error.InvalidCatalog;
    return val.string;
}

pub fn validateBase(url: []const u8) !void {
    const uri = std.Uri.parse(url) catch return error.InvalidBaseUrl;
    if (uri.host == null or uri.user != null or uri.password != null or uri.query != null or uri.fragment != null or
        std.mem.indexOfAny(u8, url, " \x00\r\n\t\\") != null) return error.InvalidBaseUrl;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) return;
    var buffer: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = (try uri.getHost(&buffer)).bytes;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "http") and
        (eq(host, "127.0.0.1") or eq(host, "[::1]") or std.ascii.eqlIgnoreCase(host, "localhost"))) return;
    return error.HttpsOrLoopbackRequired;
}

fn parseEndpoint(provider: []const u8, obj: Value) !Endpoint {
    if (provider.len == 0 or provider.len > 64) return error.InvalidCustomProvider;
    // A descriptor whose name predates a new first-party route remains
    // a custom endpoint, never a destination for ambient provider keys.
    if (ai.Provider.fromString(provider)) |built_in| {
        if (!built_in.scopedText()) return error.InvalidCustomProvider;
    }
    for (provider) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_' and ch != '.') return error.InvalidCustomProvider;
    const base = try field(obj, "baseUrl");
    try validateBase(base);
    if (obj.object.contains("apiKey") or obj.object.contains("headers") or obj.object.contains("authHeader")) return error.CatalogCredentialsUnsupported;
    const api = try field(obj, "api");
    const backend: ai.Provider = if (eq(api, "openai-completions") or eq(api, "openai-responses"))
        .openai
    else if (eq(api, "anthropic-messages"))
        .anthropic
    else if (eq(api, "google-generative-ai"))
        .google
    else
        return error.UnknownApi;
    return .{ .provider = provider, .base = base, .api = api, .backend = backend };
}

pub const Catalog = struct {
    models: []const Model = &.{},
    endpoints: []const Endpoint = &.{},

    pub fn load(arena: Allocator, io: std.Io, path: ?[]const u8) !Catalog {
        const bytes = if (path) |p| try std.Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(2 * 1024 * 1024)) else null;
        return parse(arena, bytes);
    }

    pub fn parse(arena: Allocator, source: ?[]const u8) !Catalog {
        var list: std.ArrayList(Model) = .empty;
        var endpoints: std.ArrayList(Endpoint) = .empty;
        for (ai.providers.known_models) |model| try list.append(arena, .{
            .provider = model.provider.name(),
            .id = model.id,
            .name = model.display,
        });
        // Preserve the native preset order and older explicit defaults,
        // then append all additional chat IDs from the pinned Pi release.
        // See tools/native/catalog.zig and LICENSES/pi.txt.
        const published = try std.json.parseFromSliceLeaky([]const Model, arena, @embedFile("pi-models.json"), .{});
        for (published) |snapshot| {
            var model = snapshot;
            try model.validate();
            model.catalogSource = "@earendil-works/pi-ai@1.10.0";
            for (list.items) |*entry| {
                if (!eq(entry.provider, model.provider) or !eq(entry.id, model.id)) continue;
                if (entry.catalogSource != null) return error.DuplicateModel;
                entry.* = model;
                break;
            } else try list.append(arena, model);
        }
        for (list.items) |*model| {
            const provider = ai.Provider.fromString(model.provider) orelse continue;
            if (!provider.scopedText()) continue;
            model.api = if (provider.scopedTextResponses()) "openai-responses" else "openai-completions";
            model.input = &.{"text"};
            model.reasoning = false;
            model.thinkingLevelMap = null;
        }
        if (source) |raw| {
            try @import("../ai/wire.zig").checkJson(arena, raw);
            const root = try std.json.parseFromSliceLeaky(Value, arena, raw, .{});
            if (root != .object) return error.InvalidCatalog;
            const vendors = root.object.get("providers") orelse return error.InvalidCatalog;
            if (vendors != .object or vendors.object.count() > 64) return error.InvalidCatalog;
            var it = vendors.object.iterator();
            while (it.next()) |item| {
                const provider = item.key_ptr.*;
                const obj = item.value_ptr.*;
                const endpoint = try parseEndpoint(provider, obj);
                if (ai.Provider.fromString(provider) != null) {
                    var index: usize = 0;
                    while (index < list.items.len) {
                        if (eq(list.items[index].provider, provider)) {
                            _ = list.orderedRemove(index);
                        } else {
                            index += 1;
                        }
                    }
                }
                try endpoints.append(arena, endpoint);
                const models = obj.object.get("models") orelse return error.InvalidCatalog;
                if (models != .array or models.array.items.len == 0 or models.array.items.len > max_models - list.items.len) return error.InvalidCatalog;
                const first = list.items.len;
                for (models.array.items) |val| {
                    const id = try field(val, "id");
                    try validateId(id);
                    if (val.object.contains("headers") or val.object.contains("apiKey") or val.object.contains("baseUrl") or
                        (val.object.contains("api") and !eq(try field(val, "api"), endpoint.api))) return error.UnsupportedModelOverride;
                    const name = if (val.object.contains("name")) try field(val, "name") else id;
                    for (list.items[first..]) |known| if (std.ascii.eqlIgnoreCase(known.id, id)) return error.DuplicateModel;
                    try list.append(arena, try Model.custom(arena, endpoint, val, id, name));
                }
            }
        }
        return .{ .models = list.items, .endpoints = endpoints.items };
    }

    pub fn endpointFor(self: Catalog, provider: []const u8) ?Endpoint {
        for (self.endpoints) |endpoint| if (eq(provider, endpoint.provider)) return endpoint;
        return null;
    }

    pub fn providerName(self: Catalog, name: []const u8) ?[]const u8 {
        if (ai.Provider.fromString(name)) |backend| return backend.name();
        if (self.endpointFor(name)) |endpoint| return endpoint.provider;
        return null;
    }

    pub fn includesModel(self: Catalog, provider: []const u8, id: []const u8) bool {
        for (self.models) |model| if (eq(provider, model.provider) and eq(id, model.id)) return true;
        return false;
    }

    pub fn treatsAsLocalId(self: Catalog, provider: []const u8, model: []const u8) bool {
        if (self.includesModel(provider, model)) return true;
        const parsed = reference(model);
        return parsed.thinking != null and self.includesModel(provider, parsed.id);
    }

    /// An embedded slash is a provider prefix only if that provider exists.
    pub fn qualified(self: Catalog, input: []const u8) ?struct { provider: []const u8, id: []const u8 } {
        const slash = std.mem.indexOfScalar(u8, input, '/') orelse return null;
        const provider = self.providerName(input[0..slash]) orelse return null;
        return .{ .provider = provider, .id = input[slash + 1 ..] };
    }

    pub fn providerModels(self: Catalog, arena: Allocator, provider: ?[]const u8) ![]Model {
        const p = provider orelse return arena.dupe(Model, self.models);
        var list: std.ArrayList(Model) = .empty;
        for (self.models) |m| if (eq(p, m.provider)) {
            try list.append(arena, m);
        };
        return list.items;
    }
};

pub fn nativeAntLingModels(arena: Allocator) ![]Model {
    const result = try arena.alloc(Model, ai.providers.ant_ling_models.len);
    for (ai.providers.ant_ling_models, result) |preset, *model| {
        model.* = .{
            .provider = preset.provider.name(),
            .id = preset.id,
            .name = preset.display,
            .api = "openai-completions",
            .input = &.{"text"},
            .reasoning = false,
        };
    }
    return result;
}

pub fn find(models: []const Model, id: []const u8) ?Model {
    for (models) |m| if (eq(m.id, id)) return m;
    return null;
}

pub fn matches(m: Model, text: []const u8) bool {
    var full: [64 + max_id_len + 1]u8 = undefined;
    const qualified = std.fmt.bufPrint(&full, "{s}/{s}", .{ m.provider, m.id }) catch return false;
    return std.ascii.indexOfIgnoreCase(qualified, text) != null or std.ascii.indexOfIgnoreCase(m.name, text) != null;
}

fn exactScopeRank(m: Model, query: []const u8) u8 {
    const split = m.provider.len;
    if (query.len == split + 1 + m.id.len and query[split] == '/' and
        std.ascii.eqlIgnoreCase(query[0..split], m.provider) and std.ascii.eqlIgnoreCase(query[split + 1 ..], m.id)) return 4;
    return if (std.ascii.eqlIgnoreCase(query, m.id)) 3 else 0;
}

fn rank(m: Model, query: []const u8, glob: bool) u8 {
    const exact = exactScopeRank(m, query);
    if (exact != 0) return exact;
    if (!glob) return if (matches(m, query)) 1 else 0;
    var full: [64 + max_id_len + 1]u8 = undefined;
    const qualified = std.fmt.bufPrint(&full, "{s}/{s}", .{ m.provider, m.id }) catch return 0;
    var lower: [64 + max_id_len + 1]u8 = undefined;
    const value = std.ascii.lowerString(&lower, qualified);
    return if (pattern.globMatch(query, value) or pattern.globMatch(query, value[m.provider.len + 1 ..])) 2 else 0;
}

/// Preserve declaration order. An exact match beats a fuzzy match and the first
/// pattern controls the thinking suffix for any duplicate. Never silently widen
/// a nonempty scope with no matches.
pub fn scope(arena: Allocator, models: []const Model, patterns: ?[]const []const u8) ![]const Choice {
    var choices: std.ArrayList(Choice) = .empty;
    if (patterns == null or patterns.?.len == 0) {
        for (models) |m| try choices.append(arena, .{ .model = m });
        return choices.items;
    }
    if (patterns.?.len > 256 or models.len > max_models) return error.ModelScopeTooLarge;
    var seen = [_]bool{false} ** max_models;
    for (patterns.?) |input| {
        var ref = reference(input);
        if (ref.thinking != null) {
            for (models) |m| {
                if (exactScopeRank(m, input) == 0) continue;
                ref = .{ .id = input };
                break;
            }
        }
        if (ref.id.len == 0 or ref.id.len > 384) return error.InvalidModelPattern;
        var lower: [384]u8 = undefined;
        const query = std.ascii.lowerString(&lower, ref.id);
        const glob = std.mem.indexOfAny(u8, query, "*?") != null;
        var ranks: [max_models]u8 = undefined;
        var top: u8 = 0;
        for (models, 0..) |m, i| {
            ranks[i] = rank(m, query, glob);
            top = @max(top, ranks[i]);
        }
        if (top == 0) continue;
        for (models, 0..) |m, i| {
            if (ranks[i] != top) continue;
            if (seen[i]) {
                if (top == 1) break;
                continue;
            }
            try choices.append(arena, .{ .model = m, .thinking = ref.thinking });
            seen[i] = true;
            if (top == 1) break;
        }
    }
    if (choices.items.len == 0) return error.NoModelsMatched;
    return choices.items;
}

test "scopes match provider globs and exact IDs, deduplicate and preserve suffixes" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const catalog = try Catalog.parse(arena, null);
    const openai = try catalog.providerModels(arena, "openai");
    const result = try scope(arena, openai, &.{ "gpt-4o:low", "OpenAI/GPT-4o*:high", "gpt-4o" });
    try std.testing.expectEqual(@as(usize, 4), result.len);
    try std.testing.expectEqualStrings("gpt-4o", result[0].model.id);
    try std.testing.expectEqualStrings("low", result[0].thinking.?);
    try std.testing.expectEqualStrings("high", result[1].thinking.?);
    try std.testing.expectEqualStrings("llama:8b", reference("llama:8b").id);
    try std.testing.expectError(error.NoModelsMatched, scope(arena, openai, &.{"anthropic/*"}));
}

test "catalog endpoints exclude ambient credentials, cleartext WAN and duplicate models" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    try std.testing.expectError(error.HttpsOrLoopbackRequired, validateBase("http://example.org"));
    try std.testing.expectError(error.InvalidBaseUrl, validateBase("https://example.org/?key=no"));
    try validateBase("http://127.0.0.1:7999/v1");
    try std.testing.expectError(error.CatalogCredentialsUnsupported, Catalog.parse(arena,
        \\{"providers":{"alt":{"baseUrl":"https://example.org","api":"openai-completions","apiKey":"dummy","models":[{"id":"test"}]}}}
    ));
    try std.testing.expectError(error.DuplicateModel, Catalog.parse(arena,
        \\{"providers":{"alt":{"baseUrl":"https://example.org","api":"openai-completions","models":[{"id":"A"},{"id":"a"}]}}}
    ));
}

test "scoped native routes preserve vendor slashes and independent custom catalogs" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const catalog = try Catalog.parse(a, null);
    try t.expect(catalog.treatsAsLocalId("openrouter", "openai/gpt-oss-20b"));
    try t.expect(catalog.treatsAsLocalId("openrouter", "openai/gpt-oss-20b:off"));
    try t.expect(!catalog.treatsAsLocalId("xai", "openai/gpt-oss-20b:off"));
    const qualified_id = catalog.qualified("openrouter/openai/gpt-oss-20b").?;
    try t.expectEqualStrings("openrouter", qualified_id.provider);
    try t.expectEqualStrings("openai/gpt-oss-20b", qualified_id.id);
    const custom = try Catalog.parse(a,
        \\{"providers":{"xai":{"baseUrl":"http://127.0.0.1:1819","api":"openai-completions","models":[{"id":"literal:off"}]}}}
    );
    try t.expect(custom.treatsAsLocalId("xai", "literal:off"));
    try t.expect(!custom.includesModel("xai", "grok-4.7"));
    try t.expectEqual(ai.Provider.openai, custom.endpointFor("xai").?.backend);
}

test "catalog pins all published chat IDs and preserves native defaults" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const catalog = try Catalog.parse(a, null);
    var snapshot: usize = 0;
    for (catalog.models) |model| {
        if (model.catalogSource == null) continue;
        snapshot += 1;
        try std.testing.expect(model.api != null and model.cost != null);
        try std.testing.expect(model.contextWindow.? >= model.maxTokens.?);
    }
    try std.testing.expectEqual(82, snapshot);
    for ([_]ai.Provider{ .openai, .anthropic, .google, .mock }) |provider| {
        const list = try catalog.providerModels(a, provider.name());
        try std.testing.expect(find(list, ai.providers.defaultModel(provider)) != null);
    }
}

test "model scopes preserve exact literal thinking-shaped IDs before suffix syntax" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const catalog = [_]Model{
        .{ .provider = "gateway", .id = "vendor/sky:high", .name = "Gateway shadow" },
        .{ .provider = "vendor", .id = "sky", .name = "Sky" },
        .{ .provider = "vendor", .id = "sky:high", .name = "Sky High" },
    };
    const genuine = try scope(arena, &catalog, &.{"VENDOR/SKY:HIGH"});
    try std.testing.expectEqual(@as(usize, 1), genuine.len);
    try std.testing.expectEqualStrings("vendor", genuine[0].model.provider);
    try std.testing.expectEqualStrings("sky:high", genuine[0].model.id);
    try std.testing.expect(genuine[0].thinking == null);

    const options = try scope(arena, &catalog, &.{ "vendor/sky:high:low", "vendor/sky:high", "vendor/sky:medium" });
    try std.testing.expectEqual(@as(usize, 2), options.len);
    try std.testing.expectEqualStrings("sky:high", options[0].model.id);
    try std.testing.expectEqualStrings("low", options[0].thinking.?);
    try std.testing.expectEqualStrings("sky", options[1].model.id);
    try std.testing.expectEqualStrings("medium", options[1].thinking.?);

    const gateway = try scope(arena, catalog[0..1], &.{"vendor/sky:high"});
    try std.testing.expectEqual(@as(usize, 1), gateway.len);
    try std.testing.expectEqualStrings("vendor/sky:high", gateway[0].model.id);
    try std.testing.expect(gateway[0].thinking == null);
}

test "the eight scoped text routes keep exact qualified vendor IDs and canonical metadata" {
    const t = std.testing;
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const catalog = try Catalog.parse(a, null);
    const expected = [_]struct { provider: ai.Provider, id: []const u8, credential_name: []const u8, base: []const u8 }{
        .{ .provider = .vercel_ai_gateway, .id = "anthropic/claude-sonnet-5", .credential_name = "AI_GATEWAY_API_KEY", .base = "https://ai-gateway.vercel.sh/v1" },
        .{ .provider = .opencode, .id = "glm-5.3", .credential_name = "OPENCODE_API_KEY", .base = "https://opencode.ai/inference/openai/v1" },
        .{ .provider = .huggingface, .id = "google/gemma-4-31B-it:cerebras", .credential_name = "HF_TOKEN", .base = "https://router.huggingface.co/v1" },
        .{ .provider = .fireworks, .id = "accounts/fireworks/models/glm-5p3-flash", .credential_name = "FIREWORKS_API_KEY", .base = "https://api.fireworks.ai/inference/v1" },
        .{ .provider = .together, .id = "meta-models/Muse-Glimmer-30B", .credential_name = "TOGETHER_API_KEY", .base = "https://api.together.ai/v1" },
        .{ .provider = .baseten, .id = "openai/gpt-oss-120b", .credential_name = "BASETEN_API_KEY", .base = "https://inference.baseten.co/v1" },
        .{ .provider = .minimax, .id = "MiniMax-M4", .credential_name = "MINIMAX_API_KEY", .base = "https://api.minimax.io/v1" },
        .{ .provider = .xiaomi, .id = "mimo-v2.6-flash", .credential_name = "XIAOMI_API_KEY", .base = "https://api.xiaomimimo.com/v1" },
    };
    for (expected) |row| {
        const vendor = row.provider.name();
        try t.expect(row.provider.scopedTextChat() and !row.provider.scopedTextResponses());
        try t.expectEqualStrings(row.credential_name, row.provider.credentialNames().profileName().?);
        try t.expectEqualStrings(row.base, ai.providers.defaultBaseUrl(row.provider));
        try t.expect(catalog.endpointFor(vendor) == null);
        try t.expect(catalog.treatsAsLocalId(vendor, row.id));
        const qualified_id = try std.fmt.allocPrint(a, "{s}/{s}", .{ vendor, row.id });
        const ref = catalog.qualified(qualified_id) orelse return error.MissingQualifiedFixtureModel;
        try t.expectEqualStrings(vendor, ref.provider);
        try t.expectEqualStrings(row.id, ref.id);
        const available = try catalog.providerModels(a, vendor);
        const scoped = try scope(a, available, &.{qualified_id});
        try t.expectEqual(@as(usize, 1), scoped.len);
        try t.expectEqualStrings(row.id, scoped[0].model.id);
        try t.expect(scoped[0].thinking == null);
        try t.expectEqualStrings("openai-completions", scoped[0].model.api.?);
        try t.expectEqual(@as(usize, 1), scoped[0].model.input.?.len);
        try t.expectEqualStrings("text", scoped[0].model.input.?[0]);
        try t.expectEqual(false, scoped[0].model.reasoning.?);
    }
    const routed = "google/gemma-4-31B-it:cerebras";
    try t.expectEqualStrings(routed, reference(routed).id);
    try t.expect(reference(routed).thinking == null);
    try t.expectEqualStrings(routed, reference(routed ++ ":off").id);
    try t.expectEqualStrings("off", reference(routed ++ ":off").thinking.?);
    try t.expect(!catalog.treatsAsLocalId("huggingface", "google/gemma-4-31B-it:preferred"));
    try t.expect(!catalog.treatsAsLocalId("google", routed));
}
