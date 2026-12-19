//! Read-only, local API-key readiness for the CLI. No provider requests,
//! project settings, extensions, commands, OAuth refresh or credential output.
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
const Reason = enum { provider_not_found, credentials_not_configured, invalid_state };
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
    var id = models.reference(raw).id;
    var wanted = filter;
    const literal = if (filter) |p| catalog.includesModel(p.name(), id) else false;
    if (!literal) if (catalog.qualified(id)) |q| {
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
    // Never advertise an ambient credential as valid for a custom base.
    if (p == .openai and env.get(config.ENV_OPENAI_BASE) != null) return Result.invalid(p);
    if (ai.resolveApiKey(p, null, env)) |key| {
        settings.checkedValue(key) catch return Result.invalid(p);
        return .{ .provider = p, .status = .ready };
    }
    if (dir) |profile| {
        const name = try settings.credentialKey(p.name());
        const value = settings.loadCredential(arena, io, profile, name) catch return Result.invalid(p);
        if (value) |key| {
            std.crypto.secureZero(u8, key);
            return .{ .provider = p, .status = .ready };
        }
    }
    return .{ .provider = p, .status = .not_ready, .reason = .credentials_not_configured };
}

const help =
    \\pi auth check --provider <name> [--model <id>] [--json] [--no-refresh]
    \\pi auth check --model <[provider/]id> [--json] [--no-refresh]
    \\Local API-key presence only. No network, OAuth, secret output or login.
    \\Exit: ready 0, not_ready 1, invalid 2.
;

pub fn run(arena: Allocator, io: std.Io, env: *const std.process.Environ.Map, dir: ?[]const u8, argv: []const []const u8) !u8 {
    if (argv.len == 1 and isHelp(argv[0]) or argv.len == 2 and eq(argv[0], "check") and isHelp(argv[1])) {
        try render.printLine(io, help);
        return 0;
    }
    if (argv.len == 0 or !eq(argv[0], "check")) return error.AuthCommandUnavailable;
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
