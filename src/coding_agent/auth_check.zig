//! Local API-key readiness and explicit profile key changes. No provider
//! requests, project settings, OAuth refresh or credential output.
const std = @import("std");
const ai = @import("../ai/root.zig");
const settings = @import("settings.zig");
const config = @import("../config.zig");
const models = @import("models.zig");
const render = @import("../tui/render.zig");
const Provider = ai.Provider;
const Allocator = std.mem.Allocator;

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const Options = struct {
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    json: bool = false,
};

fn parse(argv: []const []const u8) !Options {
    var opts: Options = .{};
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (eq(arg, "--json")) {
            opts.json = true;
        } else if (eq(arg, "--no-refresh") or eq(arg, "--offline")) {
            // Even without these flags no network operation is possible.
        } else if (eq(arg, "--provider") or eq(arg, "--model")) {
            const target = if (eq(arg, "--provider")) &opts.provider else &opts.model;
            if (target.* != null) return error.InvalidAuthArguments;
            i += 1;
            if (i == argv.len) return error.InvalidAuthArguments;
            const value = std.mem.trim(u8, argv[i], " \t");
            if (value.len == 0 or value.len > 512 or value[0] == '-' or value[0] == '@' or
                std.mem.indexOfAny(u8, value, "\r\n\x00") != null) return error.InvalidAuthArguments;
            target.* = value;
        } else return error.InvalidAuthArguments;
    }
    if (opts.provider == null and opts.model == null) return error.InvalidAuthArguments;
    return opts;
}

const Status = enum(u8) { ready = 0, not_ready = 1, invalid = 2 };
const Reason = enum { provider_not_found, credentials_not_configured, invalid_state, explicit_key_variable_required };
const Result = struct {
    status: Status,
    provider: ?Provider,
    reason: ?Reason = null,

    // Only enums and fixed strings cross the output boundary. Neither profile
    // contents nor an arbitrary unknown CLI argument can become a JSON value.
    fn response(self: Result, arena: Allocator, json: bool) ![]const u8 {
        if (!json) return @tagName(self.status);
        const auth_type: ?[]const u8 = if (self.status == .ready) "api_key" else null;
        return std.json.Stringify.valueAlloc(arena, .{
            .status = @tagName(self.status),
            .provider = if (self.provider) |p| p.name() else "unknown",
            .reason = self.reason,
            .authType = auth_type,
        }, .{ .emit_null_optional_fields = false });
    }

    fn invalid(provider: ?Provider) Result {
        return .{ .provider = provider, .status = .invalid, .reason = .invalid_state };
    }
};

/// Exact built-in IDs only. In particular there is no implicit default model,
/// custom base URL, or execution of a command from an untrusted models.json.
fn forModel(arena: Allocator, raw: []const u8, filter: ?Provider) !?Provider {
    const catalog = try models.Catalog.parse(arena, null);
    var wanted = filter;
    const exact = if (filter) |p| catalog.includesModel(p.name(), raw) else false;
    var id = if (exact) raw else models.reference(raw).id;
    const local_id = if (filter) |p| catalog.includesModel(p.name(), id) else false;
    if (!local_id) if (catalog.qualified(id)) |q| {
        const p = Provider.fromString(q.provider) orelse return null;
        if (wanted != null and wanted.? != p) return null;
        wanted = p;
        id = q.id;
    };
    var match: ?Provider = null;
    for (catalog.models) |m| {
        if (!eq(m.id, id)) continue;
        const p = Provider.fromString(m.provider) orelse continue;
        if (wanted != null and wanted.? != p) continue;
        if (match != null and match.? != p) return null;
        match = p;
    }
    return match;
}

fn check(arena: Allocator, io: std.Io, env: *const std.process.Environ.Map, dir: ?[]const u8, opts: Options) !Result {
    var provider: ?Provider = null;
    if (opts.provider) |name| {
        provider = Provider.fromString(name) orelse return .{
            .provider = null,
            .status = .not_ready,
            .reason = .provider_not_found,
        };
    }
    if (opts.model) |model| provider = (try forModel(arena, model, provider)) orelse return Result.invalid(provider);
    const p = provider orelse return Result.invalid(null);
    if (p == .mock) return .{ .provider = p, .status = .not_ready, .reason = .provider_not_found };
    if (p == .ant_ling) return .{ .provider = p, .status = .not_ready, .reason = .explicit_key_variable_required };
    // Never advertise an ambient credential as valid for a custom base.
    if (p == .openai and env.get(config.ENV_OPENAI_BASE) != null) return Result.invalid(p);
    if (ai.resolveApiKey(p, null, env)) |key| {
        settings.checkedValue(key) catch return Result.invalid(p);
        if (p == .xiaomi) ai.providers.requireXiaomiPaygoKey(key) catch return Result.invalid(p);
        return .{ .provider = p, .status = .ready };
    }
    if (dir) |profile| {
        const name = try settings.credentialKey(p.name());
        const value = settings.loadCredential(arena, io, profile, name) catch return Result.invalid(p);
        if (value) |key| {
            defer std.crypto.secureZero(u8, key);
            if (p == .xiaomi) ai.providers.requireXiaomiPaygoKey(key) catch return Result.invalid(p);
            return .{ .provider = p, .status = .ready };
        }
    }
    return .{ .provider = p, .status = .not_ready, .reason = .credentials_not_configured };
}

const help =
    \\pi auth check --provider <name> [--model <id>] [--json] [--no-refresh]
    \\pi auth check --model <[provider/]id> [--json] [--no-refresh]
    \\pi auth login --provider <name> --key-stdin [--agent-dir <dir>]
    \\pi auth logout --provider <name> [--agent-dir <dir>]
    \\Local API keys only. No network, OAuth or secret output.
    \\Check exit: ready 0, not_ready 1, invalid 2.
;

fn changeProvider(argv: []const []const u8, login: bool) !Provider {
    var provider: ?Provider = null;
    var piped = false;
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        if (eq(argv[i], "--provider")) {
            if (provider != null) return error.InvalidAuthArguments;
            i += 1;
            if (i == argv.len or argv[i].len > 64) return error.InvalidAuthArguments;
            provider = Provider.fromString(argv[i]) orelse return error.UnknownProvider;
            if (provider == .mock) return error.UnknownProvider;
            if (provider == .ant_ling) return error.AntLingRequiresExplicitKeyVariable;
        } else if (eq(argv[i], "--key-stdin") and login and !piped) {
            piped = true;
        } else return error.InvalidAuthArguments;
    }
    if (piped != login) return error.InvalidAuthArguments;
    return provider orelse error.InvalidAuthArguments;
}

const max_key = 4096;

fn readKey(reader: *std.Io.Reader, scratch: *[max_key + 2]u8) ![]u8 {
    var used: usize = 0;
    while (true) {
        const byte = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (used == scratch.len) return error.InvalidCredential;
        scratch[used] = byte;
        used += 1;
    }
    if (used != 0 and scratch[used - 1] == '\n') {
        used -= 1;
        if (used != 0 and scratch[used - 1] == '\r') used -= 1;
    }
    if (used > max_key) return error.InvalidCredential;
    try settings.checkedValue(scratch[0..used]);
    return scratch[0..used];
}

fn change(a: Allocator, io: std.Io, directory: ?[]const u8, login: bool, argv: []const []const u8) !u8 {
    const p = try changeProvider(argv, login);
    const selected = directory orelse return error.NoAgentDirectory;
    const key = try settings.credentialKey(p.name());
    if (login) {
        const input = std.Io.File.stdin();
        // A terminal may echo its input. Only accept an explicit redirected
        // stream; never accept a secret argument or print its bytes.
        if (input.isTty(io) catch return error.AuthKeyInputRequiresPipe) return error.AuthKeyInputRequiresPipe;
        var io_buffer: [256]u8 = undefined;
        defer std.crypto.secureZero(u8, &io_buffer);
        var reader: std.Io.File.Reader = .init(input, io, &io_buffer);
        var scratch: [max_key + 2]u8 = undefined;
        defer std.crypto.secureZero(u8, &scratch);
        const value = try readKey(&reader.interface, &scratch);
        try settings.saveCredential(a, io, selected, key, value);
        try render.printLine(io, "Saved local API key in the selected profile (plaintext). Environment keys still take priority.");
    } else {
        const removed = try settings.removeCredential(a, io, selected, key);
        try render.printLine(io, if (removed) "Removed local API key from the selected profile. Environment unchanged." else "No local API key for this provider.");
    }
    return 0;
}

pub fn run(arena: Allocator, io: std.Io, env: *const std.process.Environ.Map, dir: ?[]const u8, argv: []const []const u8) !u8 {
    if (argv.len == 1 and isHelp(argv[0]) or argv.len == 2 and
        (eq(argv[0], "check") or eq(argv[0], "login") or eq(argv[0], "logout")) and isHelp(argv[1]))
    {
        try render.printLine(io, help);
        return 0;
    }
    if (argv.len == 0) return error.AuthCommandUnavailable;
    if (eq(argv[0], "login") or eq(argv[0], "logout"))
        return change(arena, io, dir, eq(argv[0], "login"), argv[1..]);
    if (!eq(argv[0], "check")) return error.AuthCommandUnavailable;
    const opts = parse(argv[1..]) catch {
        std.debug.print("pi: InvalidAuthArguments. Use pi auth check --help.\n", .{});
        return 2;
    };
    const result = try check(arena, io, env, dir, opts);
    try render.printLine(io, try result.response(arena, opts.json));
    return @intFromEnum(result.status);
}

fn isHelp(arg: []const u8) bool {
    return eq(arg, "-h") or eq(arg, "--help");
}

test "local auth argument grammar denies secret output and incidental prompt text" {
    const t = std.testing;
    for ([_][]const []const u8{
        &.{},                                                 &.{"--json"},                                       &.{ "--model", "--no-refresh" },
        &.{ "--provider", "openai", "--credentials" },        &.{ "--provider", "openai", "--api-key", "dummy" }, &.{ "--provider", "openai", "extra" },
        &.{ "--provider", "openai", "--provider", "google" },
    }) |argv| try t.expectError(error.InvalidAuthArguments, parse(argv));
    const opts = try parse(&.{ "--json", "--no-refresh", "--model", "openai/gpt-4o", "--offline" });
    try t.expect(opts.json and opts.provider == null);
    try t.expectEqualStrings("openai/gpt-4o", opts.model.?);
}

test "auth mutation requires explicit provider and exactly one redirected key" {
    const t = std.testing;
    try t.expectEqual(Provider.openai, try changeProvider(&.{ "--provider", "openai", "--key-stdin" }, true));
    try t.expectEqual(Provider.google, try changeProvider(&.{ "--provider", "gemini" }, false));
    try t.expectError(error.InvalidAuthArguments, changeProvider(&.{ "--provider", "openai" }, true));
    try t.expectError(error.InvalidAuthArguments, changeProvider(&.{ "--provider", "openai", "--key-stdin" }, false));
    try t.expectError(error.InvalidAuthArguments, changeProvider(&.{ "--provider", "openai", "--key-stdin", "dummy" }, true));
    try t.expectError(error.UnknownProvider, changeProvider(&.{ "--provider", "mock" }, false));
    var buffer: [max_key + 2]u8 = undefined;
    defer std.crypto.secureZero(u8, &buffer);
    var good = std.Io.Reader.fixed("dummy\r\n");
    try t.expectEqualStrings("dummy", try readKey(&good, &buffer));
    for ([_][]const u8{ "", "\n", "dummy\nanother\n", "dummy\r", "two words", "a" ** (max_key + 1) }) |raw| {
        var reader = std.Io.Reader.fixed(raw);
        try t.expectError(error.InvalidCredential, readKey(&reader, &buffer));
    }
}

test "Ant Ling auth check never treats ambient or stored credentials as ready" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put(config.ENV_ANT_LING_KEY, "fixture-ant-ling-marker");
    try env.put(config.ENV_API_KEY, "fixture-generic");
    const result = try check(arena.allocator(), std.testing.io, &env, null, .{ .provider = "ant-ling", .model = "Ling-3.2-air" });
    try t.expectEqual(Provider.ant_ling, result.provider.?);
    try t.expectEqual(Status.not_ready, result.status);
    try t.expectEqual(Reason.explicit_key_variable_required, result.reason.?);
    try t.expectError(error.AntLingRequiresExplicitKeyVariable, changeProvider(&.{ "--provider", "ant-ling", "--key-stdin" }, true));
    try t.expectError(error.AntLingRequiresExplicitKeyVariable, changeProvider(&.{ "--provider", "ant-ling" }, false));
}
