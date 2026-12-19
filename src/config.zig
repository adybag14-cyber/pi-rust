//! App identity, paths (~/.pi/agent), and env var names.
const std = @import("std");
const Io = std.Io;
const builtin = @import("builtin");

pub const APP_NAME = "pi";
pub const CONFIG_DIR_NAME = ".pi";
pub const AGENT_DIR_NAME = "agent";
pub const version = "0.2.0";
pub const identity = "pi (pi-zig) coding agent " ++ version;

pub const ENV_AGENT_DIR = "PI_AGENT_DIR";
pub const ENV_SESSION_DIR = "PI_SESSION_DIR";
pub const ENV_PI_AGENT_DIR = "PI_CODING_AGENT_DIR";
pub const ENV_PI_SESSION_DIR = "PI_CODING_AGENT_SESSION_DIR";
pub const ENV_MOCK_SCRIPT = "PI_MOCK_SCRIPT";
pub const ENV_MODEL = "PI_MODEL";
pub const ENV_API_KEY = "PI_API_KEY";
pub const ENV_OPENAI_KEY = "OPENAI_API_KEY";
pub const ENV_ANTHROPIC_KEY = "ANTHROPIC_API_KEY";
pub const ENV_GOOGLE_KEY = "GOOGLE_API_KEY";
pub const ENV_GEMINI_KEY = "GEMINI_API_KEY";
pub const ENV_DEEPSEEK_KEY = "DEEPSEEK_API_KEY";
pub const ENV_CEREBRAS_KEY = "CEREBRAS_API_KEY";
pub const ENV_NVIDIA_KEY = "NVIDIA_API_KEY";
pub const ENV_OPENROUTER_KEY = "OPENROUTER_API_KEY";
pub const ENV_XAI_KEY = "XAI_API_KEY";
pub const ENV_HF_TOKEN = "HF_TOKEN";
pub const ENV_FIREWORKS_KEY = "FIREWORKS_API_KEY";
pub const ENV_TOGETHER_KEY = "TOGETHER_API_KEY";
pub const ENV_AI_GATEWAY_KEY = "AI_GATEWAY_API_KEY";
pub const ENV_OPENCODE_KEY = "OPENCODE_API_KEY";
pub const ENV_XIAOMI_KEY = "XIAOMI_API_KEY";
pub const ENV_BASETEN_KEY = "BASETEN_API_KEY";
pub const ENV_MINIMAX_KEY = "MINIMAX_API_KEY";
pub const ENV_ANT_LING_KEY = "ANT_LING_API_KEY";
pub const ENV_OPENAI_BASE = "OPENAI_BASE_URL";
pub const ENV_PROVIDER = "PI_PROVIDER";

/// Resolve home directory from env map (USERPROFILE on Windows, HOME elsewhere).
pub fn homeDir(environ: *const std.process.Environ.Map) ?[]const u8 {
    if (builtin.os.tag == .windows) {
        if (environ.get("USERPROFILE")) |h| return h;
        if (environ.get("HOME")) |h| return h;
        return null;
    }
    return environ.get("HOME");
}

/// ~/.pi
pub fn configDir(gpa: std.mem.Allocator, environ: *const std.process.Environ.Map) ![]u8 {
    const home = homeDir(environ) orelse return error.NoHomeDir;
    return try std.fs.path.join(gpa, &.{ home, CONFIG_DIR_NAME });
}

/// Preserve the native environment variables for users who keep Pi and
/// pi-zig separate. The upstream names are accepted as fallbacks.
pub fn sessionDirectoryEnv(environ: *const std.process.Environ.Map) ?[]const u8 {
    return environ.get(ENV_SESSION_DIR) orelse environ.get(ENV_PI_SESSION_DIR);
}

fn directory(gpa: std.mem.Allocator, environ: *const std.process.Environ.Map, d: []const u8, comptime invalid: anyerror) ![]u8 {
    if (std.mem.trim(u8, d, " \t").len == 0 or std.mem.indexOfAny(u8, d, "\r\n\x00") != null) return invalid;
    if (d[0] == '~' and (d.len == 1 or d[1] == '/' or d[1] == '\\')) {
        const home = homeDir(environ) orelse return error.NoHomeDir;
        if (d.len <= 2) return gpa.dupe(u8, home);
        return std.fs.path.join(gpa, &.{ home, d[2..] });
    }
    return gpa.dupe(u8, d);
}

pub fn agentDir(gpa: std.mem.Allocator, environ: *const std.process.Environ.Map) ![]u8 {
    if (environ.get(ENV_AGENT_DIR) orelse environ.get(ENV_PI_AGENT_DIR)) |d| return directory(gpa, environ, d, error.InvalidAgentDirectory);
    const home = homeDir(environ) orelse return error.NoHomeDir;
    return try std.fs.path.join(gpa, &.{ home, CONFIG_DIR_NAME, AGENT_DIR_NAME });
}

/// Set the selected profile in this process's environment map only, before
/// resolving commands or reading settings. Never save a machine-wide change.
pub fn applyAgentDir(a: std.mem.Allocator, io: Io, environ: *std.process.Environ.Map, arg: []const u8) !void {
    const expanded = try directory(a, environ, arg, error.InvalidAgentDirectory);
    defer a.free(expanded);
    const cwd = try std.process.currentPathAlloc(io, a);
    defer a.free(cwd);
    const absolute = try std.fs.path.resolve(a, &.{ cwd, expanded });
    defer a.free(absolute);
    try environ.put(ENV_AGENT_DIR, absolute);
    try environ.put(ENV_PI_AGENT_DIR, absolute);
}

/// Session storage directory for a project cwd (hash under agent dir sessions/).
pub fn sessionDirForCwd(
    gpa: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    cwd: []const u8,
    override_dir: ?[]const u8,
) ![]u8 {
    if (override_dir orelse sessionDirectoryEnv(environ)) |d| return directory(gpa, environ, d, error.InvalidSessionDirectory);
    const agent = try agentDir(gpa, environ);
    defer gpa.free(agent);
    // Simple stable folder name from cwd (sanitized)
    var hash: u64 = 14695981039346656037;
    for (cwd) |c| {
        hash ^= c;
        hash *%= 1099511628211;
    }
    const leaf = try std.fmt.allocPrint(gpa, "{x}", .{hash});
    defer gpa.free(leaf);
    return try std.fs.path.join(gpa, &.{ agent, "sessions", leaf });
}

pub fn ensureDir(io: Io, path: []const u8) !void {
    std.Io.Dir.cwd().createDirPath(io, path) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
}

test "identity contains version" {
    try std.testing.expect(std.mem.indexOf(u8, identity, version) != null);
    try std.testing.expect(std.mem.indexOf(u8, identity, "pi") != null);
}
