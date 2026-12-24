//! Strict CLI parsing. An unrecognised safety flag must not become a prompt.
const std = @import("std");

const TuiMode = @import("../tui/theme.zig").Mode;
pub const Mode = enum { text, json, rpc };
pub const EventFormat = enum { compact, pi };

pub const Args = struct {
    help: bool = false,
    version: bool = false,
    print: bool = false,
    prompt_sequence: bool = false,
    interactive: bool = false,
    max_turns: ?usize = null,
    max_output_tokens: ?usize = null,
    max_request_bytes: ?usize = null,
    context_window: ?usize = null,
    auto_compact: ?bool = null,
    retries: ?usize = null,
    request_timeout_ms: ?usize = null,
    retry_delay_ms: ?usize = null,
    mode: Mode = .text,
    event_format: ?EventFormat = null,
    provider: ?[]const u8 = null,
    api: ?[]const u8 = null,
    model: ?[]const u8 = null,
    register_model_alias: ?[]const u8 = null,
    models: ?[]const []const u8 = null,
    models_file: ?[]const u8 = null,
    key_env: ?[]const u8 = null,
    api_key: ?[]const u8 = null,
    base_url: ?[]const u8 = null,
    system_prompt: ?[]const u8 = null,
    append_system_prompt: std.ArrayList([]const u8) = .empty,
    no_default_append_system_prompt: bool = false,
    thinking: ?[]const u8 = null,
    continue_session: bool = false,
    resume_session: bool = false,
    list_sessions: bool = false,
    search_sessions: ?[]const u8 = null,
    selector_query: bool = false,
    session_relevance: bool = false,
    named_only: bool = false,
    session_previews: bool = false,
    name: ?[]const u8 = null,
    no_session: bool = false,
    session: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    session_leaf: ?[]const u8 = null,
    list_branches: ?[]const u8 = null,
    branch_tree: bool = false,
    session_stats: ?[]const u8 = null,
    view_session: ?[]const u8 = null,
    by_model: bool = false,
    session_dir: ?[]const u8 = null,
    agent_dir: ?[]const u8 = null,
    fork: ?[]const u8 = null,
    tools: ?[]const []const u8 = null,
    exclude_tools: ?[]const []const u8 = null,
    no_tools: bool = false,
    no_images: bool = false,
    read_only: bool = false,
    fuzzy_edits: bool = false,
    no_builtin_tools: bool = false,
    export_path: ?[]const u8 = null,
    archive_path: ?[]const u8 = null,
    export_html_stdout: bool = false,
    export_archive_stdin: bool = false,
    export_omit_hidden_custom: bool = false,
    require_unprojected_jsonl: bool = false,
    unprojected_entry: ?[]const u8 = null,
    migrate_source: ?[]const u8 = null,
    migrate_output: ?[]const u8 = null,
    migrate_backup: ?[]const u8 = null,
    migrate_expected_sha256: ?[32]u8 = null,
    convert_tree: bool = false,
    no_skills: bool = false,
    skills: std.ArrayList([]const u8) = .empty,
    prompt_templates: std.ArrayList([]const u8) = .empty,
    no_prompt_templates: bool = false,
    project_package_member_filters: bool = false,
    prefer_configured_resources: bool = false,
    themes: std.ArrayList([]const u8) = .empty,
    use_theme: ?[]const u8 = null,
    no_themes: bool = false,
    package_themes: bool = false,
    keybindings: ?[]const u8 = null,
    no_mcp: bool = false,
    tui_mode: ?TuiMode = null,
    no_context_files: bool = false,
    list_models: bool = false,
    explain_model: ?[]const u8 = null,
    list_models_query: ?[]const u8 = null,
    model_search: ?@import("../tui/model_search.zig").Style = null,
    offline: bool = false,
    verbose: bool = false,
    stream: bool = false,
    tool_call_deltas: bool = false,
    pi_wire_deltas: bool = false,
    pi_text_lifecycle_events: bool = false,
    report_output_cutoff: bool = false,
    pi_retry_attempt_events: bool = false,
    pi_all_request_retry_events: bool = false,
    rpc_async: bool = false,
    rpc_shell: bool = false,
    rpc_state_events: bool = false,
    rpc_settled_events: bool = false,
    json_settled_events: bool = false,
    rpc_queue_events: bool = false,
    approve: ?bool = null,
    mock_script: ?[]const u8 = null,
    file_args: std.ArrayList([]const u8) = .empty,
    messages: std.ArrayList([]const u8) = .empty,
    /// Non-prompt command, dispatched before loading project resources.
    command: ?[]const u8 = null,
    command_args: std.ArrayList([]const u8) = .empty,

    pub fn archiveStdout(self: *const Args) bool {
        return self.archive_path != null and !self.convert_tree and self.messages.items.len == 1 and
            std.mem.eql(u8, self.messages.items[0], "-");
    }
};

// A global profile selector can precede or follow a subcommand. Consume it
// only while parsing flags; text after "--" is never interpreted as a profile.
fn takeAgentDir(result: *Args, argv: []const []const u8, index: *usize) !bool {
    if (!std.mem.eql(u8, argv[index.*], "--agent-dir")) return false;
    index.* += 1;
    if (index.* >= argv.len or argv[index.*].len == 0 or argv[index.*][0] == '-') return error.InvalidAgentDirectory;
    result.agent_dir = argv[index.*];
    return true;
}

/// Do not let a missing option value turn a following restriction such as
/// -nt or -nc into a session name, path or prompt. A leading dash is legal
/// for values like a "-bash" tool modifier or a literal bullet list.
fn looksLikeFlag(word: []const u8) bool {
    if (std.mem.startsWith(u8, word, "--")) return true;
    if (word.len < 2 or word[0] != '-') return false;
    const short = [_][]const u8{
        "-a",  "-c",  "-e",  "-h", "-i", "-n", "-na", "-nbt", "-nc", "-ne",
        "-np", "-ns", "-nt", "-p", "-r", "-t", "-v",  "-xt",
    };
    for (short) |flag| if (std.mem.eql(u8, word, flag)) return true;
    return false;
}

fn isInstructionValue(word: []const u8) bool {
    // A Markdown rule ending in a line break is part of one literal argv value.
    return !looksLikeFlag(word) or std.mem.startsWith(u8, word, "---\n") or std.mem.startsWith(u8, word, "---\r\n");
}

fn printMessage(word: []const u8) bool {
    if (std.mem.startsWith(u8, word, "@")) return false;
    if (!std.mem.startsWith(u8, word, "-")) return true;
    // Accept Markdown front matter, but never treat ---no-tools as a prompt.
    return std.mem.eql(u8, word, "---") or std.mem.startsWith(u8, word, "---\n") or std.mem.startsWith(u8, word, "---\r\n");
}

fn appendPromptWord(arena: std.mem.Allocator, result: *Args, word: []const u8) !void {
    // Reserve auth even after a misplaced option. The literal -- delimiter
    // bypasses word parsing, preserving the explicit way to prompt with it.
    if (result.messages.items.len == 0 and std.mem.eql(u8, word, "auth")) return error.AuthCommandMustComeFirst;
    try result.messages.append(arena, word);
}

pub fn parseArgs(arena: std.mem.Allocator, raw_args: []const []const u8) !Args {
    var result: Args = .{};
    var denials: std.ArrayList([]const u8) = .empty;
    // skip argv[0]
    var i: usize = if (raw_args.len > 0) 1 else 0;

    // Format migration is a standalone local command. Mixed or incomplete
    // forms never fall through to a provider, RPC, or interactive prompt.
    if (i < raw_args.len and std.mem.eql(u8, raw_args[i], "--migrate-session")) {
        const args = raw_args[i + 1 ..];
        if (args.len != 1 and args.len != 3 and args.len != 5) return error.ExpectedMigrationArguments;
        if (args[0].len == 0 or std.mem.startsWith(u8, args[0], "-")) return error.ExpectedMigrationArguments;
        result.migrate_source = args[0];
        if (args.len == 5) {
            if (!std.mem.eql(u8, args[1], "--in-place") or args[2].len == 0 or args[2][0] == '-' or
                !std.mem.eql(u8, args[3], "--expect-sha256") or args[4].len != 64) return error.ExpectedMigrationArguments;
            var digest: [32]u8 = undefined;
            _ = std.fmt.hexToBytes(&digest, args[4]) catch return error.ExpectedMigrationArguments;
            result.migrate_backup = args[2];
            result.migrate_expected_sha256 = digest;
        } else if (args.len == 3) {
            if (std.mem.eql(u8, args[1], "--mode")) {
                if (!std.mem.eql(u8, args[2], "json")) return error.ExpectedMigrationArguments;
                result.mode = .json;
            } else {
                if (!std.mem.eql(u8, args[1], "--write") or args[2].len == 0 or std.mem.startsWith(u8, args[2], "-")) return error.ExpectedMigrationArguments;
                result.migrate_output = args[2];
            }
        }
        return result;
    }

    while (i < raw_args.len and try takeAgentDir(&result, raw_args, &i)) i += 1;
    // Reserve local commands early. In particular, never pass an auth
    // request or an unsupported credential operation to the model.
    if (i < raw_args.len) {
        const c = raw_args[i];
        if (std.mem.eql(u8, c, "auth") or std.mem.eql(u8, c, "mcp") or
            std.mem.eql(u8, c, "install") or std.mem.eql(u8, c, "list") or std.mem.eql(u8, c, "update") or std.mem.eql(u8, c, "config") or
            std.mem.eql(u8, c, "remove") or std.mem.eql(u8, c, "uninstall"))
        {
            result.command = c;
            i += 1;
            while (i < raw_args.len) : (i += 1) {
                if (std.mem.eql(u8, raw_args[i], "--")) {
                    try result.command_args.appendSlice(arena, raw_args[i..]);
                    break;
                }
                if (try takeAgentDir(&result, raw_args, &i)) continue;
                try result.command_args.append(arena, raw_args[i]);
            }
            return result;
        }
    }

    while (i < raw_args.len) : (i += 1) {
        if (try takeAgentDir(&result, raw_args, &i)) continue;
        const arg = raw_args[i];

        if (std.mem.eql(u8, arg, "--")) {
            try result.messages.appendSlice(arena, raw_args[i + 1 ..]);
            break;
        } else if (std.mem.eql(u8, arg, "--interactive") or std.mem.eql(u8, arg, "-i")) {
            result.interactive = true;
        } else if (std.mem.eql(u8, arg, "--max-request-bytes")) {
            i += 1;
            if (i >= raw_args.len) return error.MissingArg;
            const n = std.fmt.parseInt(usize, raw_args[i], 10) catch return error.InvalidRequestLimit;
            if (n == 0 or n > 1_000_000_000) return error.InvalidRequestLimit;
            result.max_request_bytes = n;
        } else if (std.mem.eql(u8, arg, "--request-timeout-ms")) {
            i += 1;
            if (i >= raw_args.len or looksLikeFlag(raw_args[i])) return error.MissingArg;
            const ms = std.fmt.parseInt(usize, raw_args[i], 10) catch return error.InvalidRequestTimeout;
            if (ms == 0 or ms > 3_600_000) return error.InvalidRequestTimeout;
            result.request_timeout_ms = ms;
        } else if (std.mem.eql(u8, arg, "--retries") or std.mem.eql(u8, arg, "--retry-delay-ms")) {
            i += 1;
            if (i >= raw_args.len) return error.MissingArg;
            const n = std.fmt.parseInt(usize, raw_args[i], 10) catch return error.InvalidRetryPolicy;
            if (std.mem.eql(u8, arg, "--retries")) {
                if (n > 5) return error.InvalidRetryPolicy;
                result.retries = n;
            } else {
                if (n < 10 or n > 60_000) return error.InvalidRetryPolicy;
                result.retry_delay_ms = n;
            }
        } else if (std.mem.eql(u8, arg, "--context-window")) {
            i += 1;
            if (i >= raw_args.len or looksLikeFlag(raw_args[i])) return error.MissingArg;
            const n = std.fmt.parseInt(usize, raw_args[i], 10) catch return error.InvalidContextWindow;
            if (n == 0 or n > 1_000_000_000) return error.InvalidContextWindow;
            result.context_window = n;
        } else if (std.mem.eql(u8, arg, "--auto-compact") or std.mem.eql(u8, arg, "--no-auto-compact")) {
            result.auto_compact = std.mem.eql(u8, arg, "--auto-compact");
        } else if (std.mem.eql(u8, arg, "--max-turns")) {
            i += 1;
            if (i >= raw_args.len or looksLikeFlag(raw_args[i])) return error.MissingArg;
            const n = std.fmt.parseInt(usize, raw_args[i], 10) catch return error.InvalidTurnLimit;
            if (n == 0 or n > 10000) return error.InvalidTurnLimit;
            result.max_turns = n;
        } else if (std.mem.eql(u8, arg, "--max-output-tokens")) {
            i += 1;
            if (i >= raw_args.len or looksLikeFlag(raw_args[i])) return error.MissingArg;
            const n = std.fmt.parseInt(usize, raw_args[i], 10) catch return error.InvalidOutputLimit;
            if (n == 0 or n > 1_000_000_000) return error.InvalidOutputLimit;
            result.max_output_tokens = n;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            result.help = true;
        } else if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-v")) {
            result.version = true;
        } else if (std.mem.eql(u8, arg, "--event-format")) {
            i += 1;
            if (i >= raw_args.len) return error.MissingArg;
            result.event_format = std.meta.stringToEnum(EventFormat, raw_args[i]) orelse return error.InvalidEventFormat;
        } else if (std.mem.eql(u8, arg, "--mode")) {
            i += 1;
            if (i >= raw_args.len or looksLikeFlag(raw_args[i])) return error.MissingArg;
            if (std.mem.eql(u8, raw_args[i], "text")) result.mode = .text else if (std.mem.eql(u8, raw_args[i], "json")) result.mode = .json else if (std.mem.eql(u8, raw_args[i], "rpc")) result.mode = .rpc else return error.UnknownMode;
        } else if (std.mem.eql(u8, arg, "--continue") or std.mem.eql(u8, arg, "-c")) {
            result.continue_session = true;
        } else if (std.mem.eql(u8, arg, "--session-previews")) {
            result.session_previews = true;
        } else if (std.mem.eql(u8, arg, "--session-relevance")) {
            result.session_relevance = true;
        } else if (std.mem.eql(u8, arg, "--named-only")) {
            result.named_only = true;
        } else if (std.mem.eql(u8, arg, "--search-sessions") or std.mem.eql(u8, arg, "--selector-query")) {
            result.selector_query = std.mem.eql(u8, arg, "--selector-query");
            i += 1;
            if (i >= raw_args.len or looksLikeFlag(raw_args[i])) return error.MissingArg;
            if (result.search_sessions != null) return error.DuplicateSearch;
            result.search_sessions = raw_args[i];
        } else if (std.mem.eql(u8, arg, "--list-sessions")) {
            result.list_sessions = true;
        } else if (std.mem.eql(u8, arg, "--resume") or std.mem.eql(u8, arg, "-r")) {
            result.resume_session = true;
        } else if (std.mem.eql(u8, arg, "--api")) {
            i += 1;
            if (i >= raw_args.len or looksLikeFlag(raw_args[i])) return error.MissingArg;
            result.api = raw_args[i];
        } else if (std.mem.eql(u8, arg, "--provider")) {
            i += 1;
            if (i >= raw_args.len or looksLikeFlag(raw_args[i])) return error.MissingArg;
            result.provider = raw_args[i];
        } else if (std.mem.eql(u8, arg, "--models")) {
            i += 1;
            if (i >= raw_args.len or looksLikeFlag(raw_args[i])) return error.MissingArg;
            result.models = try splitCsv(arena, raw_args[i]);
        } else if (std.mem.eql(u8, arg, "--models-file")) {
            i += 1;
            if (i >= raw_args.len or looksLikeFlag(raw_args[i])) return error.MissingArg;
            result.models_file = raw_args[i];
        } else if (std.mem.eql(u8, arg, "--api-key-env")) {
            i += 1;
            if (i >= raw_args.len or raw_args[i].len == 0) return error.MissingArg;
            for (raw_args[i]) |ch| if (ch != '_' and !std.ascii.isAlphanumeric(ch)) return error.InvalidKeyVariable;
            // A terminal-only identifier is not a provider credential source.
            if (std.ascii.eqlIgnoreCase(raw_args[i], "OSC7577_TOKEN")) return error.InvalidKeyVariable;
            result.key_env = raw_args[i];
        } else if (std.mem.eql(u8, arg, "--model")) {
            i += 1;
            if (i >= raw_args.len or looksLikeFlag(raw_args[i])) return error.MissingArg;
            result.model = raw_args[i];
        } else if (std.mem.eql(u8, arg, "--register-model-alias")) {
            i += 1;
            if (i >= raw_args.len or raw_args[i].len == 0 or looksLikeFlag(raw_args[i])) return error.MissingArg;
            if (result.register_model_alias != null) return error.DuplicateModelAlias;
            result.register_model_alias = raw_args[i];
        } else if (std.mem.eql(u8, arg, "--api-key")) {
            i += 1;
            if (i >= raw_args.len or looksLikeFlag(raw_args[i])) return error.MissingArg;
            result.api_key = raw_args[i];
        } else if (std.mem.eql(u8, arg, "--base-url")) {
            i += 1;
            if (i >= raw_args.len or looksLikeFlag(raw_args[i])) return error.MissingArg;
            result.base_url = raw_args[i];
        } else if (std.mem.eql(u8, arg, "--system-prompt")) {
            i += 1;
            if (i >= raw_args.len or !isInstructionValue(raw_args[i])) return error.MissingArg;
            result.system_prompt = raw_args[i];
        } else if (std.mem.eql(u8, arg, "--append-system-prompt")) {
            i += 1;
            if (i >= raw_args.len or !isInstructionValue(raw_args[i])) return error.MissingArg;
            try result.append_system_prompt.append(arena, raw_args[i]);
        } else if (std.mem.eql(u8, arg, "--no-default-append-system-prompt")) {
            result.no_default_append_system_prompt = true;
        } else if (std.mem.eql(u8, arg, "--name") or std.mem.eql(u8, arg, "-n")) {
            i += 1;
            if (i >= raw_args.len or looksLikeFlag(raw_args[i])) return error.MissingArg;
            result.name = raw_args[i];
        } else if (std.mem.eql(u8, arg, "--no-session")) {
            result.no_session = true;
        } else if (std.mem.eql(u8, arg, "--view-session")) {
            i += 1;
            if (i >= raw_args.len or raw_args[i].len == 0 or looksLikeFlag(raw_args[i])) return error.MissingArg;
            if (result.view_session != null) return error.ConflictingSessions;
            result.view_session = raw_args[i];
        } else if (std.mem.eql(u8, arg, "--by-model")) {
            if (result.by_model) return error.ConflictingSessions;
            result.by_model = true;
        } else if (std.mem.eql(u8, arg, "--tree")) {
            result.branch_tree = true;
        } else if (std.mem.eql(u8, arg, "--session-leaf") or std.mem.eql(u8, arg, "--list-branches") or std.mem.eql(u8, arg, "--session-stats")) {
            i += 1;
            if (i >= raw_args.len or raw_args[i].len == 0 or looksLikeFlag(raw_args[i])) return error.MissingArg;
            const dest = if (std.mem.eql(u8, arg, "--session-leaf")) &result.session_leaf else if (std.mem.eql(u8, arg, "--session-stats")) &result.session_stats else &result.list_branches;
            if (dest.* != null) return error.ConflictingSessions;
            dest.* = raw_args[i];
        } else if (std.mem.eql(u8, arg, "--session-id")) {
            i += 1;
            if (i >= raw_args.len) return error.MissingArg;
            if (result.session_id != null) return error.ConflictingSessions;
            try @import("../agent/session.zig").validateSessionId(raw_args[i]);
            result.session_id = raw_args[i];
        } else if (std.mem.eql(u8, arg, "--session")) {
            i += 1;
            if (i >= raw_args.len or looksLikeFlag(raw_args[i])) return error.MissingArg;
            result.session = raw_args[i];
        } else if (std.mem.eql(u8, arg, "--session-dir")) {
            i += 1;
            if (i >= raw_args.len or looksLikeFlag(raw_args[i])) return error.MissingArg;
            result.session_dir = raw_args[i];
        } else if (std.mem.eql(u8, arg, "--fork")) {
            i += 1;
            if (i >= raw_args.len or looksLikeFlag(raw_args[i])) return error.MissingArg;
            result.fork = raw_args[i];
        } else if (std.mem.eql(u8, arg, "--fuzzy-edits")) {
            result.fuzzy_edits = true;
        } else if (std.mem.eql(u8, arg, "--read-only")) {
            result.read_only = true;
        } else if (std.mem.eql(u8, arg, "--no-images")) {
            result.no_images = true;
        } else if (std.mem.eql(u8, arg, "--no-tools") or std.mem.eql(u8, arg, "-nt")) {
            result.no_tools = true;
        } else if (std.mem.eql(u8, arg, "--no-builtin-tools") or std.mem.eql(u8, arg, "-nbt")) {
            result.no_builtin_tools = true;
            result.no_tools = true;
        } else if (std.mem.eql(u8, arg, "--tools") or std.mem.eql(u8, arg, "-t")) {
            i += 1;
            if (i >= raw_args.len or looksLikeFlag(raw_args[i])) return error.MissingArg;
            if (result.tools != null) return error.DuplicateToolSelection;
            result.tools = try splitCsv(arena, raw_args[i]);
        } else if (std.mem.eql(u8, arg, "--exclude-tools") or std.mem.eql(u8, arg, "-xt")) {
            i += 1;
            if (i >= raw_args.len or looksLikeFlag(raw_args[i])) return error.MissingArg;
            const builtin = @import("../agent/tools.zig");
            const excluded = try splitCsv(arena, raw_args[i]);
            for (excluded) |pattern| {
                for (builtin.all_tool_names) |name| {
                    if (builtin.matchGlob(pattern, name)) break;
                } else return error.UnknownToolExclusion;
            }
            try denials.appendSlice(arena, excluded);
            result.exclude_tools = denials.items;
        } else if (std.mem.eql(u8, arg, "--thinking")) {
            i += 1;
            if (i >= raw_args.len or looksLikeFlag(raw_args[i])) return error.MissingArg;
            result.thinking = raw_args[i];
        } else if (std.mem.eql(u8, arg, "--prompt-sequence")) {
            result.prompt_sequence = true;
            result.no_tools = true;
            result.offline = true;
            result.print = true;
        } else if (std.mem.eql(u8, arg, "--print") or std.mem.eql(u8, arg, "-p")) {
            result.print = true;
            // optional next message if not a flag
            if (i + 1 < raw_args.len) {
                const next = raw_args[i + 1];
                if (printMessage(next)) {
                    try appendPromptWord(arena, &result, next);
                    i += 1;
                }
            }
        } else if (std.mem.eql(u8, arg, "--export-jsonl") or std.mem.eql(u8, arg, "--export-html") or std.mem.eql(u8, arg, "--convert-tree")) {
            if (result.archive_path != null) return error.ConflictingExport;
            result.convert_tree = std.mem.eql(u8, arg, "--convert-tree");
            result.export_html_stdout = std.mem.eql(u8, arg, "--export-html");
            i += 1;
            if (i >= raw_args.len or looksLikeFlag(raw_args[i])) return error.MissingArg;
            result.archive_path = raw_args[i];
        } else if (std.mem.eql(u8, arg, "--archive-stdin")) {
            result.export_archive_stdin = true;
        } else if (std.mem.eql(u8, arg, "--export-omit-hidden-custom")) {
            result.export_omit_hidden_custom = true;
        } else if (std.mem.eql(u8, arg, "--require-unprojected-jsonl")) {
            result.require_unprojected_jsonl = true;
        } else if (std.mem.eql(u8, arg, "--unprojected-entry")) {
            if (result.unprojected_entry != null) return error.ConflictingExport;
            i += 1;
            if (i >= raw_args.len or looksLikeFlag(raw_args[i])) return error.MissingArg;
            const id = raw_args[i];
            if (id.len == 0 or id.len > 512 or std.mem.indexOfScalar(u8, id, 0) != null or !std.unicode.utf8ValidateSlice(id))
                return error.InvalidUnprojectedEntry;
            result.unprojected_entry = id;
        } else if (std.mem.eql(u8, arg, "--export")) {
            i += 1;
            if (i >= raw_args.len or looksLikeFlag(raw_args[i])) return error.MissingArg;
            result.export_path = raw_args[i];
        } else if (std.mem.eql(u8, arg, "--skill")) {
            i += 1;
            if (i >= raw_args.len or looksLikeFlag(raw_args[i])) return error.MissingArg;
            try result.skills.append(arena, raw_args[i]);
        } else if (std.mem.eql(u8, arg, "--theme") or std.mem.eql(u8, arg, "--use-theme") or std.mem.eql(u8, arg, "--tui-mode")) {
            i += 1;
            if (i >= raw_args.len or std.mem.startsWith(u8, raw_args[i], "-") or raw_args[i].len == 0) return error.MissingArg;
            if (std.mem.eql(u8, arg, "--theme")) {
                if (result.themes.items.len >= 64) return error.TooManyThemes;
                try result.themes.append(arena, raw_args[i]);
            } else if (std.mem.eql(u8, arg, "--use-theme")) {
                result.use_theme = raw_args[i];
            } else result.tui_mode = std.meta.stringToEnum(TuiMode, raw_args[i]) orelse return error.InvalidTuiMode;
        } else if (std.mem.eql(u8, arg, "--extension") or std.mem.eql(u8, arg, "-e")) {
            // Never load a supplied module or reinterpret it as prompt text.
            return error.ExtensionRuntimeUnavailable;
        } else if (std.mem.eql(u8, arg, "--no-mcp") or std.mem.eql(u8, arg, "--no-extensions") or std.mem.eql(u8, arg, "-ne")) {
            result.no_mcp = true;
        } else if (std.mem.eql(u8, arg, "--keybindings")) {
            i += 1;
            if (i >= raw_args.len or raw_args[i].len == 0 or raw_args[i][0] == '-') return error.MissingArg;
            result.keybindings = raw_args[i];
        } else if (std.mem.eql(u8, arg, "--no-themes")) {
            result.no_themes = true;
        } else if (std.mem.eql(u8, arg, "--package-themes")) {
            result.package_themes = true;
        } else if (std.mem.eql(u8, arg, "--prompt-template")) {
            i += 1;
            if (i >= raw_args.len or looksLikeFlag(raw_args[i])) return error.MissingArg;
            try result.prompt_templates.append(arena, raw_args[i]);
        } else if (std.mem.eql(u8, arg, "--no-skills") or std.mem.eql(u8, arg, "-ns")) {
            result.no_skills = true;
        } else if (std.mem.eql(u8, arg, "--no-prompt-templates") or std.mem.eql(u8, arg, "-np")) {
            result.no_prompt_templates = true;
        } else if (std.mem.eql(u8, arg, "--project-package-member-filters")) {
            result.project_package_member_filters = true;
        } else if (std.mem.eql(u8, arg, "--prefer-configured-resources")) {
            result.prefer_configured_resources = true;
        } else if (std.mem.eql(u8, arg, "--no-context-files") or std.mem.eql(u8, arg, "-nc")) {
            result.no_context_files = true;
        } else if (std.mem.eql(u8, arg, "--model-search")) {
            if (result.model_search != null) return error.DuplicateModelSearch;
            i += 1;
            if (i >= raw_args.len or looksLikeFlag(raw_args[i])) return error.MissingArg;
            result.model_search = std.meta.stringToEnum(@import("../tui/model_search.zig").Style, raw_args[i]) orelse return error.InvalidModelSearch;
        } else if (std.mem.eql(u8, arg, "--explain-model")) {
            if (result.list_models) return error.ConflictingModelQuery;
            i += 1;
            if (i >= raw_args.len or looksLikeFlag(raw_args[i])) return error.MissingArg;
            result.explain_model = raw_args[i];
            result.list_models = true;
        } else if (std.mem.eql(u8, arg, "--list-models")) {
            if (result.explain_model != null) return error.ConflictingModelQuery;
            if (i + 1 < raw_args.len and !std.mem.startsWith(u8, raw_args[i + 1], "-") and !std.mem.startsWith(u8, raw_args[i + 1], "@")) {
                result.list_models_query = raw_args[i + 1];
                i += 1;
            }
            result.list_models = true;
        } else if (std.mem.eql(u8, arg, "--rpc-shell")) {
            result.rpc_shell = true;
        } else if (std.mem.eql(u8, arg, "--rpc-async")) {
            result.rpc_async = true;
        } else if (std.mem.eql(u8, arg, "--rpc-state-events")) {
            result.rpc_state_events = true;
        } else if (std.mem.eql(u8, arg, "--rpc-settled-events")) {
            result.rpc_settled_events = true;
        } else if (std.mem.eql(u8, arg, "--json-settled-events")) {
            result.json_settled_events = true;
        } else if (std.mem.eql(u8, arg, "--rpc-queue-events")) {
            result.rpc_queue_events = true;
        } else if (std.mem.eql(u8, arg, "--tool-call-deltas")) {
            result.tool_call_deltas = true;
        } else if (std.mem.eql(u8, arg, "--pi-wire-deltas")) {
            result.pi_wire_deltas = true;
        } else if (std.mem.eql(u8, arg, "--pi-text-lifecycle-events")) {
            result.pi_text_lifecycle_events = true;
        } else if (std.mem.eql(u8, arg, "--report-output-cutoff")) {
            result.report_output_cutoff = true;
        } else if (std.mem.eql(u8, arg, "--pi-retry-attempt-events")) {
            result.pi_retry_attempt_events = true;
        } else if (std.mem.eql(u8, arg, "--pi-all-request-retry-events")) {
            result.pi_all_request_retry_events = true;
        } else if (std.mem.eql(u8, arg, "--stream")) {
            result.stream = true;
        } else if (std.mem.eql(u8, arg, "--verbose")) {
            result.verbose = true;
        } else if (std.mem.eql(u8, arg, "--approve") or std.mem.eql(u8, arg, "-a")) {
            result.approve = true;
        } else if (std.mem.eql(u8, arg, "--no-approve") or std.mem.eql(u8, arg, "-na")) {
            result.approve = false;
        } else if (std.mem.eql(u8, arg, "--offline")) {
            result.offline = true;
        } else if (std.mem.eql(u8, arg, "--mock-script")) {
            i += 1;
            if (i >= raw_args.len or looksLikeFlag(raw_args[i])) return error.MissingArg;
            result.mock_script = raw_args[i];
        } else if (std.mem.startsWith(u8, arg, "--mock-script=")) {
            result.mock_script = arg["--mock-script=".len..];
        } else if (std.mem.startsWith(u8, arg, "@")) {
            try result.file_args.append(arena, arg[1..]);
        } else if (std.mem.eql(u8, arg, "-") and result.archive_path != null and !result.convert_tree) {
            if (result.messages.items.len != 0) return error.ExpectedSingleOutputPath;
            try appendPromptWord(arena, &result, arg);
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return error.UnknownOption;
        } else {
            try appendPromptWord(arena, &result, arg);
        }
    }
    // Deliberately opt-in and script-only. A misplaced space in a normal
    // prompt must not authorize multiple requests or tool invocations.
    if (result.prompt_sequence) {
        if (result.command != null or result.mode == .rpc or result.interactive or result.list_models or
            result.export_path != null or result.archive_path != null) return error.ConflictingModes;
        if (result.mock_script == null or result.mock_script.?.len == 0) return error.ExpectedMockScript;
        if (result.tools != null) return error.SequenceDisallowsTools;
        if (result.messages.items.len == 0) return error.ExpectedPrompt;
        if (result.messages.items.len > 64) return error.TooManyPrompts;
        for (result.messages.items) |piece| {
            if (std.mem.trim(u8, piece, " \n\r\t").len == 0) return error.ExpectedPrompt;
        }
    }
    if (result.explain_model != null and (result.model_search != null or result.models != null or result.model != null or
        result.thinking != null or result.api != null or result.api_key != null or result.key_env != null or
        result.base_url != null or result.session != null or result.view_session != null or result.continue_session or
        result.resume_session or result.list_sessions or result.fork != null)) return error.ConflictingModelQuery;
    if ((result.explain_model != null or result.model_search != null) and (!result.list_models or result.mode == .rpc or result.interactive or
        result.print or result.command != null or result.messages.items.len != 0 or result.file_args.items.len != 0 or
        result.export_path != null or result.archive_path != null)) return error.ExpectedModelList;
    if (result.key_env != null and result.api_key != null) return error.ConflictingKeySources;
    if (result.event_format != null and result.mode != .json) return error.ExpectedJsonMode;
    if ((result.tool_call_deltas or result.pi_wire_deltas) and (!result.stream or (result.mode != .rpc and result.event_format != .pi)))
        return error.ExpectedPiStream;
    if (result.pi_text_lifecycle_events and !result.pi_wire_deltas) return error.ExpectedPiTextLifecycleStream;
    if ((result.rpc_async or result.rpc_shell or result.rpc_state_events or result.rpc_settled_events or result.rpc_queue_events) and result.mode != .rpc) return error.ExpectedRpcMode;
    if (result.json_settled_events and (result.mode != .json or result.event_format != .pi or
        result.list_models or result.list_sessions or result.search_sessions != null or result.session_previews or result.resume_session)) return error.ExpectedPiJsonPrompt;
    if (result.pi_retry_attempt_events and (!result.pi_wire_deltas or
        !(if (result.mode == .rpc) result.rpc_settled_events else result.event_format == .pi and result.json_settled_events)))
        return error.ExpectedPiRetryAttemptStream;
    if (result.pi_all_request_retry_events and !result.pi_retry_attempt_events)
        return error.ExpectedPiRetryAttemptStream;
    if (result.unprojected_entry != null and !result.help and !result.version and
        (!result.require_unprojected_jsonl or result.command != null or result.migrate_source != null or
            result.view_session != null or result.list_branches != null or result.session_stats != null or
            result.list_sessions or result.resume_session or result.name != null or result.report_output_cutoff))
        return error.ExpectedUnprojectedJsonlExport;
    if (result.require_unprojected_jsonl and !result.help and !result.version) {
        const archive_input = result.archive_path orelse return error.ExpectedUnprojectedJsonlExport;
        if (archive_input.len == 0 or std.mem.eql(u8, archive_input, "-") or
            result.convert_tree or result.export_html_stdout or result.export_archive_stdin or
            result.export_omit_hidden_custom or result.session_leaf != null or result.list_models or
            result.register_model_alias != null or result.prompt_templates.items.len != 0)
            return error.ExpectedUnprojectedJsonlExport;
    }
    const archive_stdout = result.archiveStdout();
    const archive_stdin = result.export_archive_stdin and !result.convert_tree and
        std.mem.eql(u8, result.archive_path orelse "", "-");
    const archive_pipe_file = archive_stdin and !archive_stdout and result.messages.items.len == 1;
    if (result.export_html_stdout and !archive_stdout and !archive_pipe_file) return error.ExpectedRedirectedHtmlExport;
    if (result.export_archive_stdin and (!archive_stdin or (!archive_stdout and !archive_pipe_file)))
        return error.ExpectedArchivePipe;
    if ((archive_stdout or archive_pipe_file) and (result.command != null or result.migrate_source != null or
        result.list_models or result.list_sessions or result.resume_session or result.prompt_templates.items.len != 0))
        return error.ConflictingExport;
    if (archive_pipe_file) {
        // Before admitting any stdin bytes, pin the explicit output format.
        const ext = std.fs.path.extension(result.messages.items[0]);
        if (result.export_html_stdout) {
            if (!std.ascii.eqlIgnoreCase(ext, ".html") and !std.ascii.eqlIgnoreCase(ext, ".htm"))
                return error.ExpectedHtmlPath;
        } else if (!std.ascii.eqlIgnoreCase(ext, ".jsonl")) return error.ExpectedJsonlPath;
    }
    if (result.export_omit_hidden_custom) {
        if (result.convert_tree or result.migrate_source != null or result.command != null or
            result.print or result.interactive or result.mode != .text or result.list_models or result.list_sessions or
            result.resume_session or result.prompt_templates.items.len != 0 or
            result.file_args.items.len != 0) return error.ExpectedSingleBranchJsonlExport;

        if (result.archive_path != null) {
            if (result.export_path != null or result.messages.items.len != 1) return error.ExpectedSingleBranchJsonlExport;
            if (!archive_stdout and !archive_pipe_file and
                !std.ascii.eqlIgnoreCase(std.fs.path.extension(result.messages.items[0]), ".jsonl"))
                return error.ExpectedJsonlPath;
        } else {
            const export_arg = result.export_path orelse return error.ExpectedSingleBranchJsonlExport;
            const selects_saved = result.session != null or result.continue_session;
            if (result.messages.items.len != @as(usize, if (selects_saved) 0 else 1))
                return error.ExpectedSingleBranchJsonlExport;
            const destination = if (selects_saved) export_arg else result.messages.items[0];
            if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(destination), ".jsonl"))
                return error.ExpectedSingleBranchJsonlExport;
        }
    }
    if (result.convert_tree and (result.session_leaf != null or result.list_models)) return error.ConflictingExport;
    if (result.archive_path != null and (result.export_path != null or result.session != null or result.continue_session or result.file_args.items.len != 0 or result.print)) return error.ConflictingExport;
    if ((result.archive_path != null or result.export_path != null) and (result.fork != null or result.interactive or result.mode != .text)) return error.ConflictingExport;
    if (result.interactive and (result.print or result.mode != .text)) return error.ConflictingModes;
    if (result.mode == .rpc and (result.messages.items.len > 0 or result.file_args.items.len > 0 or result.export_path != null or result.print)) return error.ConflictingRpcInput;
    if (result.no_default_append_system_prompt and result.mode != .text) return error.ConflictingModes;
    if (result.project_package_member_filters and
        (!result.interactive or result.print or result.mode != .text or result.list_models or result.register_model_alias != null))
        return error.ProjectPackageMemberFiltersRequireInteractive;
    if (result.prefer_configured_resources and
        (!result.interactive or result.print or result.mode != .text or result.list_models or result.register_model_alias != null))
        return error.ConfiguredResourcePrecedenceRequiresInteractive;
    if (result.session_relevance and !result.selector_query) return error.ExpectedSelectorQuery;
    if (result.named_only and result.search_sessions == null and !result.session_previews) return error.ExpectedSearchQuery;
    if (result.search_sessions != null or result.session_previews) {
        if (result.list_models or result.prompt_templates.items.len > 0) return error.ConflictingSessions;
        if (!result.resume_session) result.list_sessions = true;
    }
    if ((result.list_sessions or result.resume_session) and
        (result.session != null or result.fork != null or result.continue_session or result.mode == .rpc or
            result.export_path != null or result.archive_path != null or result.print)) return error.ConflictingSessions;
    if (result.list_sessions and (result.resume_session or result.messages.items.len != 0 or result.file_args.items.len != 0 or result.interactive)) return error.ConflictingSessions;
    if (result.view_session != null and (result.mode == .rpc or result.list_sessions or result.resume_session or
        result.list_branches != null or result.session_stats != null or result.session_id != null or result.session != null or
        result.fork != null or result.continue_session or result.messages.items.len != 0 or result.file_args.items.len != 0 or
        result.interactive or result.export_path != null or result.archive_path != null or result.command != null or
        result.list_models or result.print or result.event_format != null or result.prompt_templates.items.len != 0))
        return error.ConflictingSessions;
    if (result.branch_tree and result.list_branches == null) return error.MissingSessionSource;
    if (result.list_branches != null and (result.command != null or result.list_models or result.print or result.event_format != null or result.prompt_templates.items.len != 0)) return error.ConflictingSessions;
    if (result.by_model and result.session_stats == null) return error.MissingSessionSource;
    if (result.session_stats != null and (result.list_branches != null or result.command != null or result.list_models or result.print or result.event_format != null or result.prompt_templates.items.len != 0)) return error.ConflictingSessions;
    if ((result.list_branches != null or result.session_stats != null) and (result.mode == .rpc or result.list_sessions or result.resume_session or (result.list_branches != null and result.session_leaf != null) or result.session_id != null or result.session != null or result.fork != null or result.continue_session or result.messages.items.len != 0 or result.file_args.items.len != 0 or result.interactive or result.export_path != null or result.archive_path != null)) return error.ConflictingSessions;
    if (result.session_leaf != null and result.view_session == null and result.session_stats == null and result.session == null and result.fork == null and result.archive_path == null and result.export_path == null) return error.MissingSessionSource;
    if (result.session_id != null and (result.session != null or result.continue_session or result.resume_session or result.list_sessions or result.archive_path != null or result.export_path != null)) return error.ConflictingSessions;
    if (result.session != null and result.fork != null) return error.ConflictingSessions;
    if (result.continue_session and (result.session != null or result.fork != null)) return error.ConflictingSessions;
    const plain_list_sessions = result.list_sessions and result.search_sessions == null and !result.session_previews and
        !result.list_models and result.register_model_alias == null and !result.report_output_cutoff;
    // An explicit rename must not silently disappear into an offline read.
    if (!result.help and !result.version and result.name != null and
        (result.view_session != null or result.list_branches != null or result.session_stats != null or plain_list_sessions))
        return error.ConflictingSessions;
    return result;
}

test "explicit unprojected export entry requires the strict named archive route" {
    const t = std.testing;
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const parsed = try parseArgs(a, &.{ "pi", "--export-jsonl", "owned.jsonl", "-", "--require-unprojected-jsonl", "--unprojected-entry", "leaf-2" });
    try t.expectEqualStrings("leaf-2", parsed.unprojected_entry.?);
    try t.expect(parsed.session_leaf == null and parsed.archiveStdout());
    try t.expectError(error.ExpectedUnprojectedJsonlExport, parseArgs(a, &.{ "pi", "--export-jsonl", "owned.jsonl", "-", "--unprojected-entry", "leaf-2" }));
    try t.expectError(error.ExpectedUnprojectedJsonlExport, parseArgs(a, &.{ "pi", "--archive-stdin", "--export-jsonl", "-", "-", "--require-unprojected-jsonl", "--unprojected-entry", "leaf-2" }));
    try t.expectError(error.ExpectedUnprojectedJsonlExport, parseArgs(a, &.{ "pi", "--export-jsonl", "owned.jsonl", "-", "--require-unprojected-jsonl", "--session-leaf", "ordinary", "--unprojected-entry", "leaf-2" }));
    try t.expectError(error.ConflictingExport, parseArgs(a, &.{ "pi", "--export-jsonl", "owned.jsonl", "-", "--require-unprojected-jsonl", "--unprojected-entry", "leaf-2", "--unprojected-entry", "another" }));
    try t.expectError(error.InvalidUnprojectedEntry, parseArgs(a, &.{ "pi", "--export-jsonl", "owned.jsonl", "-", "--require-unprojected-jsonl", "--unprojected-entry", "" }));
    try t.expectError(error.InvalidUnprojectedEntry, parseArgs(a, &.{ "pi", "--export-jsonl", "owned.jsonl", "-", "--require-unprojected-jsonl", "--unprojected-entry", "x" ** 513 }));
    const old = try parseArgs(a, &.{ "pi", "--export-jsonl", "owned.jsonl", "-", "--require-unprojected-jsonl" });
    try t.expect(old.unprojected_entry == null and old.require_unprojected_jsonl);
}

fn splitCsv(arena: std.mem.Allocator, s: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, s, ',');
    while (it.next()) |part| {
        const t = std.mem.trim(u8, part, " \t");
        if (t.len == 0) return error.InvalidToolSelection;
        try list.append(arena, t);
    }
    return try list.toOwnedSlice(arena);
}

pub fn printHelp(writer: anytype) !void {
    try writer.writeAll(
        \\pi - AI coding assistant (Zig rewrite of earendil-works/pi)
        \\
        \\Usage:
        \\  pi [options] [@files...] [messages...]
        \\  pi auth check --provider NAME [--model ID] [--json] [--no-refresh]
        \\  pi auth login --provider NAME --key-stdin [--agent-dir DIR]
        \\  pi auth logout --provider NAME [--agent-dir DIR]
        \\  pi auth check --model [provider/]ID [--json]  (local status only; no secrets)
        \\  pi install path:./local-pkg [--local]
        \\  pi mcp list [--config FILE] [--json] [--probe NAME --port N [--resource-summary]]
        \\  pi list [--local]
        \\  pi update [name] [--local] (local path validation only)
        \\  pi config [--local] [<name> (--enable|--disable) (skills|prompts)]
        \\  pi remove <name>
        \\
        \\Options:
        \\  -h, --help                 Show help
        \\  -v, --version              Show version
        \\  --provider <name>          openai | anthropic | google | deepseek | cerebras | nvidia | openrouter | xai
        \\                             huggingface | fireworks | together
        \\                             vercel-ai-gateway | opencode | xiaomi | baseten | minimax | mock
        \\                             ant-ling (requires --no-tools --api-key-env ANT_LING_API_KEY)
        \\  --api <name>               openai-responses or openai-completions
        \\  --model <id>               [provider/]ID[:thinking]
        \\  --register-model-alias NAME  Local canonical Responses only: requires exact --model, --no-tools and --no-mcp
        \\                              Use /model --alias NAME to select that physical model.
        \\  --models <patterns>        Ordered comma-separated cycling patterns
        \\  --models-file <file>       Inert custom Pi providers JSON, no credentials
        \\  --api-key-env <NAME>       Explicit environment variable for provider key
        \\  --api-key <key>            API key (or env vars)
        \\  --base-url <url>           Custom URL requires an explicit key or key env
        \\  --system-prompt <text>     Replace system prompt (text or @path)
        \\  --append-system-prompt <t> Append text or @path; repeatable
        \\  --no-default-append-system-prompt  Skip automatic APPEND_SYSTEM.md (foreground text)
        \\  --mode text|json|rpc       Output mode
        \\  --event-format pi|compact  JSON mode: Pi-style lifecycle or native events
        \\  -p, --print                One-shot (automatic with piped stdin)
        \\  -i, --interactive          Keep REPL when reading scripted commands
        \\  --max-request-bytes <n>    Cap each HTTP JSON body before connecting
        \\  --request-timeout-ms <n>   Per-model-call deadline (1..3600000, opt-in)
        \\  --retries <n>              Retry explicit transient responses (0..5, opt-in)
        \\  --retry-delay-ms <n>       Base delay (10..60000, default 2000)
        \\  --context-window <n>       Override or lower the estimated context budget
        \\  --[no-]auto-compact        Toggle local compaction before a prompt
        \\  --max-output-tokens <n>    Request an output ceiling per call (also limited by catalog)
        \\  --max-turns <count>        Stop after 1..10000 provider calls (default 16)
        \\  --                         Remaining arguments are literal text
        \\  --agent-dir <path>         Global profile (settings, resources, credentials)
        \\  -c, --continue             Continue most recent session
        \\  -r, --resume               Pick a session (fullscreen search or number/ID)
        \\  --list-sessions            List saved sessions without a provider
        \\  --search-sessions <text>   Search active text, ID or name; works with --resume
        \\  --selector-query <text>    Terms, "phrases", or re:pattern; current project
        \\  --session-relevance        Rank --selector-query results instead of recent first
        \\  --named-only               Filter search or previews to sessions with names
        \\  --session-previews         Include first user text (may be private)
        \\  --session <path|id>        Session file or id
        \\  --list-branches <file>     Show only branch IDs, not contents
        \\  --tree                     With --list-branches: all IDs and links
        \\  --view-session <file>      Read projected text or JSONL without starting a provider
        \\  --session-stats <file>     Audit all rows or one --session-leaf ancestry; --mode json for details
        \\  --by-model                Include recorded provider/API/model IDs with --session-stats
        \\  --session-leaf <entry>     Use one source ancestry in a derived session
        \\  --session-id <id>          Open exact ID or create it; can name a new fork
        \\  --session-dir <dir>        Session storage directory
        \\  --fork <path|id>           Fork session into new file
        \\  --no-session               Do not persist session
        \\  -n, --name <name>          Session name
        \\  -t, --tools <list>         Allowlist or modifiers, e.g. +grep,-bash
        \\  -xt, --exclude-tools <l>   Deny matching built-ins; repeatable
        \\  --read-only                Disable write, edit and shell tools
        \\  --fuzzy-edits              Allow bounded Unicode/punctuation matches (1 MiB)
        \\  -nt, --no-tools            Disable all tools
        \\  -nbt, --no-builtin-tools   Disable built-in tools (same as --no-tools)
        \\  --thinking <level>         Append thinking guidance to system prompt
        \\  --export-jsonl IN OUT      Write a new active-branch Pi v3 archive
        \\  --export-html IN -         Write only offline HTML to redirected stdout
        \\  --archive-stdin            Read piped JSONL with --export-jsonl - OUT or --export-html - OUT
        \\                            OUT is - for stdout, or a new .jsonl/.html/.htm matching the format
        \\  --export-omit-hidden-custom
        \\                            With --export-jsonl or piped --export-html, omit hidden custom rows and their bookmarks
        \\  --require-unprojected-jsonl
        \\                            With --export-jsonl FILE OUT, reject projected active ancestry
        \\  --unprojected-entry ID     Check one exact stored ancestry instead; requires --require-unprojected-jsonl
        \\  --convert-tree IN OUT      Convert ALL message branches: native <-> Pi JSONL
        \\  --migrate-session IN [--write NEW | --mode json]
        \\                            Validate Pi JSONL, report validation as JSON, or create a new v3 file
        \\  --migrate-session IN --in-place BACKUP.bak --expect-sha256 HEX
        \\                            Upgrade a named private legacy file, retaining a verified new sibling backup
        \\  --export IN [OUT]          Local HTML (default) or Pi v3 (.jsonl)
        \\  -p MSG --export OUT.html   Run a prompt, then export the result
        \\  --session IN --export OUT  Also supports the native spelling
        \\  --skill <name|path>        Filter by name or add a Markdown file/directory
        \\  -ns, --no-skills           Disable skill discovery
        \\  --theme <file|dir>          Register interactive JSON themes; repeatable
        \\  --use-theme <name>          Select an interactive color scheme
        \\  --no-mcp                    Disable interactive MCP inspection
        \\  --no-extensions, -ne        Disable MCP; executable -e/--extension unavailable
        \\  --no-themes                 Disable automatic theme discovery, not --theme
        \\  --package-themes            Opt into literal JSON from admitted local packages
        \\  --keybindings <file>       Interactive named-action keys (JSON)
        \\  --tui-mode <mode>           regular (default) or fullscreen (TTY only)
        \\  --prompt-template <n|path> Append a named template or register Markdown path
        \\  -np, --no-prompt-templates Disable prompt templates
        \\  --project-package-member-filters
        \\                            Narrow admitted project Markdown packages (-i, with --approve)
        \\  --prefer-configured-resources
        \\                            Prefer configured local Markdown for name collisions (-i)
        \\  -nc, --no-context-files    Skip AGENTS.md / CLAUDE.md
        \\  --list-models [query]      List known models
        \\  --model-search STYLE       With --list-models: list (table), selector or scope (ranked)
        \\  --explain-model REFERENCE  Inspect a local ID/provider match without selecting a client
        \\  --stream                   Incremental provider text (SSE)
        \\  --tool-call-deltas         One validated argument delta per call (RPC/Pi events with --stream)
        \\  --pi-wire-deltas           Omit cumulative message snapshots from RPC/Pi stream updates
        \\  --pi-text-lifecycle-events Add bounded text-segment markers on compact Pi streams
        \\  --report-output-cutoff    Preserve proven bounded partial text (still fails): explicit OpenAI Chat with tools disabled; or explicit canonical non-stream OpenAI Responses, Anthropic Messages, or Google with --print --no-tools --max-output-tokens.
        \\  --pi-retry-attempt-events  Observe admitted first-request retries (Pi wire and settlement required)
        \\  --pi-all-request-retry-events
        \\                            Also observe later admitted retries; requires --pi-retry-attempt-events
        \\  --rpc-shell                Allow direct local RPC shell requests (off by default)
        \\  --rpc-async                Live RPC steering, follow-up and cooperative abort
        \\  --rpc-state-events         Emit effective thinking-level changes before RPC responses
        \\  --rpc-settled-events       Emit one final settlement event for a started RPC prompt
        \\  --json-settled-events      Emit final settlement for started Pi JSON prompts
        \\  --rpc-queue-events         Emit text-only queue changes on a local RPC stream
        \\  --verbose                  Verbose tool output
        \\  --offline                  Require --mock-script / PI_MOCK_SCRIPT
        \\  -a, --approve              Trust project-local .pi resources
        \\  -na, --no-approve          Ignore project-local resources (default)
        \\  --mock-script <file>       Scripted mock model JSON
        \\  --prompt-sequence          One turn per argument (1..64); requires explicit
        \\                             --mock-script, implies --print --no-tools --offline
        \\  --no-images                Reject image attachments
        \\  @file                      Attach UTF-8 text or PNG/JPEG/GIF/WebP
        \\
        \\Env:
        \\  OPENAI_API_KEY, ANTHROPIC_API_KEY, GOOGLE_API_KEY, GEMINI_API_KEY,
        \\  PI_API_KEY, PI_MODEL, PI_PROVIDER, OPENAI_BASE_URL, PI_MOCK_SCRIPT,
        \\  PI_AGENT_DIR, PI_SESSION_DIR
        \\
        \\Interactive slash commands:
        \\  /help /quit /exit /session /new /name /model /models /cycle-model /compact /export /export-jsonl
        \\  /backup /import /import-copy /fork /clone /tree /reload /hotkeys /changelog /copy
        \\  /login /logout /settings /resume /commands /thinking /skill:<name>
        \\
    );
}

test "standalone migration JSON validation rejects mixed or write forms" {
    const a = std.testing.allocator;
    const report = try parseArgs(a, &.{ "pi", "--migrate-session", "archive.jsonl", "--mode", "json" });
    try std.testing.expectEqual(Mode.json, report.mode);
    try std.testing.expectEqualStrings("archive.jsonl", report.migrate_source.?);
    try std.testing.expect(report.migrate_output == null);
    try std.testing.expect(report.messages.items.len == 0);

    const write = try parseArgs(a, &.{ "pi", "--migrate-session", "archive.jsonl", "--write", "copy.jsonl" });
    try std.testing.expectEqual(Mode.text, write.mode);
    try std.testing.expectEqualStrings("copy.jsonl", write.migrate_output.?);
    try std.testing.expectError(error.ExpectedMigrationArguments, parseArgs(a, &.{ "pi", "--migrate-session", "archive.jsonl", "--mode", "rpc" }));
    try std.testing.expectError(error.ExpectedMigrationArguments, parseArgs(a, &.{ "pi", "--migrate-session", "archive.jsonl", "--mode", "json", "--write", "copy.jsonl" }));
    try std.testing.expectError(error.ExpectedMigrationArguments, parseArgs(a, &.{ "pi", "--migrate-session", "archive.jsonl", "--mode" }));
}

test "standalone in-place migration requires explicit backup and full expected digest" {
    const t = std.testing;
    const hash = "0123456789ABCDEF" ** 4;
    const parsed = try parseArgs(t.allocator, &.{ "pi", "--migrate-session", "archive.jsonl", "--in-place", "archive.bak", "--expect-sha256", hash });
    try t.expectEqual(Mode.text, parsed.mode);
    try t.expectEqualStrings("archive.jsonl", parsed.migrate_source.?);
    try t.expectEqualStrings("archive.bak", parsed.migrate_backup.?);
    try t.expectEqualSlices(u8, &([_]u8{ 0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef } ** 4), &parsed.migrate_expected_sha256.?);
    try t.expect(parsed.migrate_output == null and parsed.messages.items.len == 0);
    for ([_][]const []const u8{
        &.{ "pi", "--migrate-session", "archive.jsonl", "--in-place", "archive.bak" },
        &.{ "pi", "--migrate-session", "archive.jsonl", "--in-place", "--write", "--expect-sha256", hash },
        &.{ "pi", "--migrate-session", "archive.jsonl", "--in-place", "archive.bak", "--expect-sha256", "00" },
        &.{ "pi", "--migrate-session", "archive.jsonl", "--in-place", "archive.bak", "--expect-sha256", "z" ** 64 },
        &.{ "pi", "--migrate-session", "archive.jsonl", "--write", "archive.jsonl", "--expect-sha256", hash },
        &.{ "pi", "--migrate-session", "archive.jsonl", "--in-place", "archive.bak", "--expect-sha256", hash, "--mode", "json" },
    }) |argv| try t.expectError(error.ExpectedMigrationArguments, parseArgs(t.allocator, argv));
}

test "plain saved session listing refuses an explicit session name without affecting title routes" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const title = "  fictional saved title  ";

    for ([_][]const u8{ "text", "json" }) |mode| {
        const listing = try parseArgs(a, &.{ "pi", "--list-sessions", "--mode", mode });
        try t.expect(listing.list_sessions and listing.name == null);
        for ([_][]const u8{ "--name", "-n" }) |flag| {
            try t.expectError(error.ConflictingSessions, parseArgs(a, &.{ "pi", "--list-sessions", "--mode", mode, flag, title }));
            try t.expectError(error.ConflictingSessions, parseArgs(a, &.{ "pi", flag, title, "--mode", mode, "--list-sessions" }));
        }
    }

    const launch = try parseArgs(a, &.{ "pi", "-i", "--name", title });
    try t.expect(launch.interactive and launch.mode == .text and !launch.list_sessions and !launch.resume_session);
    try t.expectEqualStrings(title, launch.name.?);
    const resume_args = try parseArgs(a, &.{ "pi", "--resume", "-n", title, "-i" });
    try t.expect(resume_args.interactive and resume_args.resume_session and !resume_args.list_sessions);
    try t.expectEqualStrings(title, resume_args.name.?);
    const resume_json = try parseArgs(a, &.{ "pi", "-r", "--name", title, "--mode", "json" });
    try t.expect(resume_json.mode == .json and resume_json.resume_session and !resume_json.list_sessions);
    try t.expectEqualStrings(title, resume_json.name.?);

    for ([_][]const []const u8{
        &.{ "pi", "--search-sessions", "fictional", "--name", title },
        &.{ "pi", "--session-previews", "-n", title },
        &.{ "pi", "--list-sessions", "--session-previews", "-n", title },
    }) |args| {
        const discovery = try parseArgs(a, args);
        try t.expect(discovery.list_sessions and !discovery.resume_session);
        try t.expectEqualStrings(title, discovery.name.?);
    }

    const models = try parseArgs(a, &.{ "pi", "--list-models", "--name", title });
    try t.expect(models.list_models and !models.list_sessions);
    const alias = try parseArgs(a, &.{ "pi", "--register-model-alias", "fixture", "--list-sessions", "-n", title });
    try t.expect(alias.register_model_alias != null and alias.list_sessions);
    const cutoff = try parseArgs(a, &.{ "pi", "--report-output-cutoff", "--list-sessions", "-n", title });
    try t.expect(cutoff.report_output_cutoff and cutoff.list_sessions);
    try t.expectError(error.MissingSessionSource, parseArgs(a, &.{ "pi", "--tree", "--list-sessions", "--name", title }));

    const help = try parseArgs(a, &.{ "pi", "-h", "--list-sessions", "--name", title });
    try t.expect(help.help and help.list_sessions);
    const version = try parseArgs(a, &.{ "pi", "--list-sessions", "-n", title, "--version" });
    try t.expect(version.version and version.list_sessions);
}

test "parse print and tools" {
    const arena = std.testing.allocator;
    const raw = [_][]const u8{ "pi", "-p", "--tools", "read,write", "--mock-script", "m.json", "hello" };
    // messages list uses arena appends that need free - use a real arena
    var aimpl: std.heap.ArenaAllocator = .init(arena);
    defer aimpl.deinit();
    const a = aimpl.allocator();
    const args = try parseArgs(a, &raw);
    try std.testing.expect(args.print);
    try std.testing.expectEqualStrings("m.json", args.mock_script.?);
    try std.testing.expect(args.tools != null);
    try std.testing.expectEqual(@as(usize, 2), args.tools.?.len);
    try std.testing.expectEqualStrings("hello", args.messages.items[0]);
}

test "conventional append opt-out is a foreground text flag" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const flag = "--no-default-append-system-prompt";

    const ordinary = try parseArgs(alloc, &.{"pi"});
    try t.expect(!ordinary.no_default_append_system_prompt);
    const alone = try parseArgs(alloc, &.{ "pi", flag });
    try t.expect(alone.no_default_append_system_prompt);
    try t.expectEqual(@as(usize, 0), alone.append_system_prompt.items.len);

    const selected = try parseArgs(alloc, &.{
        "pi", "--append-system-prompt", "first", flag, "--append-system-prompt", "@second.md", "--append-system-prompt", "@@third",
    });
    try t.expect(selected.no_default_append_system_prompt);
    try t.expectEqual(@as(usize, 3), selected.append_system_prompt.items.len);
    try t.expectEqualStrings("first", selected.append_system_prompt.items[0]);
    try t.expectEqualStrings("@second.md", selected.append_system_prompt.items[1]);
    try t.expectEqualStrings("@@third", selected.append_system_prompt.items[2]);
    for ([_][]const u8{ "json", "rpc" }) |mode|
        try t.expectError(error.ConflictingModes, parseArgs(alloc, &.{ "pi", flag, "--mode", mode }));
    try t.expectError(error.UnknownOption, parseArgs(alloc, &.{ "pi", "--no-default-append-system-prompt=false" }));
    try t.expectError(error.MissingArg, parseArgs(alloc, &.{ "pi", "--append-system-prompt", flag }));

    const literal = try parseArgs(alloc, &.{ "pi", "--", flag });
    try t.expect(!literal.no_default_append_system_prompt);
    try t.expectEqualStrings(flag, literal.messages.items[0]);
}

test "configured resource precedence requires explicit foreground selection" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const flag = "--prefer-configured-resources";

    const ordinary = try parseArgs(a, &.{ "pi", "-i", "--approve" });
    try t.expect(!ordinary.prefer_configured_resources);
    const opted = try parseArgs(a, &.{ "pi", "-i", flag, "--no-approve", "-ns", "-np" });
    try t.expect(opted.interactive and opted.prefer_configured_resources and opted.no_skills and opted.no_prompt_templates);
    try t.expectEqual(@as(?bool, false), opted.approve);
    try t.expect(!opted.project_package_member_filters);
    for ([_][]const []const u8{
        &.{ "pi", flag },
        &.{ "pi", flag, "--approve" },
        &.{ "pi", flag, "-p", "offline control" },
        &.{ "pi", flag, "--mode", "json" },
        &.{ "pi", flag, "--mode", "rpc" },
        &.{ "pi", "-i", flag, "--list-models" },
    }) |args| try t.expectError(error.ConfiguredResourcePrecedenceRequiresInteractive, parseArgs(a, args));
    const literal = try parseArgs(a, &.{ "pi", "-i", "--", flag });
    try t.expect(!literal.prefer_configured_resources);
    try t.expectEqualStrings(flag, literal.messages.items[0]);
}

test "terminal marker name cannot select provider credentials" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for ([_][]const u8{ "OSC7577_TOKEN", "osc7577_token", "oSc7577_ToKeN" }) |reserved| {
        try t.expectError(error.InvalidKeyVariable, parseArgs(a, &.{ "pi", "--provider", "openai", "--api-key-env", reserved }));
    }

    const normal = try parseArgs(a, &.{ "pi", "--provider", "openai", "--api-key-env", "PI_FIXTURE_PROVIDER_KEY" });
    try t.expect(normal.key_env != null);
    try t.expectEqualStrings("PI_FIXTURE_PROVIDER_KEY", normal.key_env.?);

    const literal = try parseArgs(a, &.{ "pi", "-p", "--", "--api-key-env", "OSC7577_TOKEN" });
    try t.expect(literal.key_env == null);
    try t.expectEqual(@as(usize, 2), literal.messages.items.len);
    try t.expectEqualStrings("--api-key-env", literal.messages.items[0]);
    try t.expectEqualStrings("OSC7577_TOKEN", literal.messages.items[1]);
}

test "agent dir can surround a command, not consume a flag or override literal text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cmd = try parseArgs(a, &.{ "pi", "--agent-dir", "one", "list", "--agent-dir", "two" });
    try std.testing.expectEqualStrings("list", cmd.command.?);
    try std.testing.expectEqualStrings("two", cmd.agent_dir.?);
    try std.testing.expectEqual(0, cmd.command_args.items.len);
    const opts = try parseArgs(a, &.{ "pi", "-p", "--agent-dir", "one", "--", "--agent-dir", "text" });
    try std.testing.expectEqualStrings("one", opts.agent_dir.?);
    try std.testing.expectEqualStrings("--agent-dir", opts.messages.items[0]);
    try std.testing.expectError(error.InvalidAgentDirectory, parseArgs(a, &.{ "pi", "--agent-dir", "-nt" }));
}
