//! Inert Pi-style provider descriptors and ordered same-provider model scopes.
//! All allocations have startup-arena lifetime. No key, header, command or
//! plugin from a catalog is read as executable configuration.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ai = @import("../ai/root.zig");
const pattern = @import("../agent/pattern.zig");
const resources = @import("resources.zig");

pub const Model = struct {
    provider: []const u8,
    id: []const u8,
    name: []const u8,
};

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

const max_models = 1024;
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
    if (provider.len == 0 or provider.len > 64 or ai.Provider.fromString(provider) != null) return error.InvalidCustomProvider;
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
        if (source) |raw| {
            const root = try std.json.parseFromSliceLeaky(Value, arena, raw, .{});
            if (root != .object) return error.InvalidCatalog;
            const vendors = root.object.get("providers") orelse return error.InvalidCatalog;
            if (vendors != .object or vendors.object.count() > 64) return error.InvalidCatalog;
            var it = vendors.object.iterator();
            while (it.next()) |item| {
                const provider = item.key_ptr.*;
                const obj = item.value_ptr.*;
                const endpoint = try parseEndpoint(provider, obj);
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
                    try list.append(arena, .{ .provider = provider, .id = id, .name = name });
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

    /// An embedded slash is a provider prefix only if that provider exists.
    pub fn qualified(self: Catalog, input: []const u8) ?struct { provider: []const u8, id: []const u8 } {
        const slash = std.mem.indexOfScalar(u8, input, '/') orelse return null;
        const provider = self.providerName(input[0..slash]) orelse return null;
        return .{ .provider = provider, .id = input[slash + 1 ..] };
    }

    pub fn providerModels(self: Catalog, arena: Allocator, provider: ?[]const u8) ![]const Model {
        const p = provider orelse return self.models;
        var list: std.ArrayList(Model) = .empty;
        for (self.models) |m| if (eq(p, m.provider)) {
            try list.append(arena, m);
        };
        return list.items;
    }
};

pub fn find(models: []const Model, id: []const u8) ?Model {
    for (models) |m| if (eq(m.id, id)) return m;
    return null;
}

pub fn matches(m: Model, text: []const u8) bool {
    var full: [64 + max_id_len + 1]u8 = undefined;
    const qualified = std.fmt.bufPrint(&full, "{s}/{s}", .{ m.provider, m.id }) catch return false;
    return std.ascii.indexOfIgnoreCase(qualified, text) != null or std.ascii.indexOfIgnoreCase(m.name, text) != null;
}

fn rank(m: Model, query: []const u8, glob: bool) u8 {
    var full: [64 + max_id_len + 1]u8 = undefined;
    const qualified = std.fmt.bufPrint(&full, "{s}/{s}", .{ m.provider, m.id }) catch return 0;
    if (std.ascii.eqlIgnoreCase(query, qualified) or std.ascii.eqlIgnoreCase(query, m.id)) return 3;
    if (!glob) return if (matches(m, query)) 1 else 0;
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
        const ref = reference(input);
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
    try std.testing.expectEqual(@as(usize, 2), result.len);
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
