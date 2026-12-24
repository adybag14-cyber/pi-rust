//! pi-zig CLI: full coding agent (print / interactive / json / rpc).
const std = @import("std");
const Io = std.Io;
const pi_zig = @import("pi_zig");

const config = pi_zig.config;
const ai = pi_zig.ai;
const agent = pi_zig.agent;
const tui = pi_zig.tui;
const coding = pi_zig.coding_agent;

pub fn main(init: std.process.Init) void {
    start(init) catch |err| {
        // Keep diagnostics out of stdout, which may carry JSONL or RPC.
        std.debug.print("pi: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}

/// Stdin has an explicit archive-only route. Enforce the normal archive
/// byte limit before parsing or writing anything to the output pipe.
fn readPipedExport(gpa: std.mem.Allocator, io: Io, leaf: ?[]const u8, html_stdout: bool) !agent.session.Session {
    if (try Io.File.stdin().isTty(io)) return error.RedirectArchiveInput;
    const Session = agent.session.Session;
    var buffer: [8192]u8 = undefined;
    var reader: Io.File.Reader = .init(.stdin(), io, &buffer);
    const bytes = reader.interface.allocRemaining(gpa, .limited(Session.max_session_bytes + 1)) catch |err| switch (err) {
        error.StreamTooLong => return error.SessionTooLarge,
        else => return err,
    };
    defer gpa.free(bytes);
    const marker = "\xEF\xBB\xBF";
    if (html_stdout and std.mem.startsWith(u8, bytes, marker)) {
        if (bytes.len > Session.max_session_bytes) return error.SessionTooLarge;
        return Session.parseJsonlAt(gpa, bytes[marker.len..], leaf);
    }
    return Session.parseJsonlAt(gpa, bytes, leaf);
}

fn displayId(a: std.mem.Allocator, id: []const u8) ![]const u8 {
    // Imported IDs can contain newlines, direction changes and escape bytes.
    // Keep the compact format for simple identifiers and quote everything else.
    for (id) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "._:-", c) == null)
            return try std.json.Stringify.valueAlloc(a, id, .{ .escape_unicode = true });
    }
    return id;
}

fn listTree(gpa: std.mem.Allocator, io: Io, path: []const u8, json: bool) !void {
    var tree = try agent.session.fileTree(gpa, io, path);
    defer tree.deinit();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    for (tree.entries) |node| {
        defer _ = scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        if (json) {
            try tui.render.writeAll(io, try std.json.Stringify.valueAlloc(a, node, .{ .escape_unicode = true }));
            try tui.render.writeAll(io, "\n");
        } else {
            const marker: u8 = if (node.active) '*' else if (node.onActivePath) '.' else ' ';
            // Numeric depth, not indentation: output stays linear on long chains.
            const parent = if (node.parentId) |p| try std.json.Stringify.valueAlloc(a, p, .{ .escape_unicode = true }) else "null";
            const id = try std.json.Stringify.valueAlloc(a, node.entryId, .{ .escape_unicode = true });
            try tui.render.printLine(io, try std.fmt.allocPrint(a, "{c} {s} parent={s} depth={d} children={d}", .{ marker, id, parent, node.depth, node.childCount }));
        }
    }
}

fn aliasLaunchModel(cli: coding.args.Args) ![]const u8 {
    if (cli.help or cli.version or cli.command != null or cli.print or cli.mode != .text or
        cli.event_format != null or cli.prompt_sequence or cli.list_models or cli.list_sessions or cli.resume_session or
        cli.session != null or cli.continue_session or cli.session_id != null or cli.session_leaf != null or cli.fork != null or
        cli.view_session != null or cli.list_branches != null or cli.session_stats != null or cli.archive_path != null or
        cli.migrate_source != null or cli.export_path != null or cli.messages.items.len != 0 or cli.file_args.items.len != 0 or
        cli.prompt_templates.items.len != 0 or cli.skills.items.len != 0 or (cli.approve orelse false))
        return error.ModelAliasRequiresForeground;
    if (!std.mem.eql(u8, cli.provider orelse "", "openai") or
        !std.mem.eql(u8, cli.api orelse "", "openai-responses") or cli.models_file != null or
        cli.base_url != null or cli.offline or cli.mock_script != null)
        return error.ModelAliasRequiresCanonicalResponses;
    if (!cli.no_tools or !cli.no_mcp or cli.tools != null or cli.rpc_shell)
        return error.ModelAliasRequiresNoTools;
    const id = cli.model orelse return error.ModelAliasRequiresExplicitPhysicalModel;
    try coding.models.validateId(id);
    return id;
}

fn checkAliasNativeRoute(provider: ai.Provider, responses: bool, custom: bool, base_override: ?[]const u8, offline: bool) !void {
    if (provider != .openai or !responses or custom or base_override != null or offline)
        return error.ModelAliasRequiresCanonicalResponses;
}

fn start(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const gpa = init.gpa;
    const io = init.io;
    const environ: *const std.process.Environ.Map = init.environ_map;

    const color_output_enabled = environ.get("NO_COLOR") == null and
        !std.mem.eql(u8, environ.get("TERM") orelse "", "dumb") and (Io.File.stdout().isTty(io) catch false);
    tui.render.setColor(color_output_enabled);

    const raw_args = try init.minimal.args.toSlice(arena);
    var cli = try coding.args.parseArgs(arena, raw_args);
    const alias_launch_model = if (cli.register_model_alias != null) try aliasLaunchModel(cli) else null;
    if (cli.command) |cmd| if (coding.packages.commandHelp(cmd, cli.command_args.items)) |help| {
        try tui.render.printLine(io, "Usage:");
        try tui.render.printLine(io, help.usage);
        return tui.render.printLine(io, help.detail);
    };
    if (cli.agent_dir) |d| try config.applyAgentDir(arena, io, init.environ_map, d);
    if (environ.get("PI_OFFLINE")) |offline| {
        const flag = std.mem.trim(u8, offline, " \t\r\n");
        if (std.mem.eql(u8, flag, "1") or std.ascii.eqlIgnoreCase(flag, "true") or std.ascii.eqlIgnoreCase(flag, "yes")) cli.offline = true;
    }

    if (cli.help) {
        var buf: [64]u8 = undefined;
        var stdout: Io.File.Writer = .init(.stdout(), io, &buf);
        try coding.args.printHelp(&stdout.interface);
        try stdout.interface.flush();
        return;
    }
    if (cli.version) {
        try tui.render.printLine(io, config.identity);
        return;
    }

    if (cli.report_output_cutoff) {
        const collected = cli.mode == .text and cli.print and !cli.stream and !cli.verbose;
        const compact = cli.mode == .json and cli.event_format == .pi and cli.stream and cli.pi_wire_deltas;
        if ((!collected and !compact) or cli.interactive or cli.command != null or cli.prompt_sequence or
            cli.messages.items.len == 0 or cli.file_args.items.len != 0 or !cli.no_tools or cli.tools != null or
            cli.view_session != null or cli.list_branches != null or cli.session_stats != null or
            cli.archive_path != null or cli.export_path != null or cli.migrate_source != null or cli.fork != null or
            cli.list_models or cli.list_sessions or cli.resume_session or cli.register_model_alias != null)
            return error.ExpectedChatOutputCutoff;
    }

    if (cli.migrate_source) |input| {
        if (cli.mode == .json and (cli.migrate_output != null or cli.migrate_backup != null)) return error.ExpectedMigrationArguments;
        const info = if (cli.migrate_backup) |backup|
            try coding.pi_archive.migrateInPlace(gpa, io, input, backup, cli.migrate_expected_sha256 orelse return error.ExpectedMigrationArguments)
        else if (cli.migrate_output) |output|
            try coding.pi_archive.migrateCopy(gpa, io, input, output)
        else
            try coding.pi_archive.validateNamedMigration(gpa, io, input);
        // Do not print any session text, identifiers, or file paths.
        if (cli.mode == .json) {
            const report = try std.json.Stringify.valueAlloc(arena, .{
                .scope = "session-migration-validation",
                .sourceVersion = info.original_version,
                .targetVersion = @as(u8, 3),
                .entries = info.entries,
            }, .{});
            try tui.render.writeAll(io, report);
            return tui.render.writeAll(io, "\n");
        }
        const action = if (cli.migrate_backup != null)
            if (info.original_version == 3) "already current; unchanged" else "migrated in place; verified backup retained"
        else if (cli.migrate_output == null) "validated" else "wrote new copy";
        const unit = if (info.entries == 1) "entry" else "entries";
        return tui.render.printLine(io, try std.fmt.allocPrint(arena, "Pi session v{d} -> v3: {d} {s}; {s}", .{ info.original_version, info.entries, unit, action }));
    }

    if (cli.view_session) |input| {
        var source = try agent.session.Session.loadAt(gpa, io, input, cli.session_leaf);
        defer source.deinit();
        return tui.render.transcript(io, gpa, &source, cli.mode == .json);
    }

    if (cli.list_models) {
        try listModels(arena, io, cli);
        return;
    }

    const agent_dir: ?[]const u8 = config.agentDir(arena, environ) catch |err| switch (err) {
        error.NoHomeDir => null,
        else => return err,
    };

    // Standalone commands do not open a session or read project settings.
    if (cli.command) |cmd| {
        if (std.mem.eql(u8, cmd, "auth")) {
            const code = try coding.auth_check.run(arena, io, environ, agent_dir, cli.command_args.items);
            if (code != 0) std.process.exit(code);
            return;
        }
        if (std.mem.eql(u8, cmd, "mcp")) return coding.mcp.run(gpa, io, agent_dir, cli.command_args.items, cli.offline);
        try runPackageCommand(gpa, io, environ, arena, cmd, cli.command_args.items, cli.agent_dir == null);
        return;
    }

    const cwd = try std.process.currentPathAlloc(io, arena);

    if (cli.session_stats) |path| {
        var detail = if (cli.by_model) try agent.session.fileUsageByModelAt(gpa, io, path, cli.session_leaf) else null;
        defer if (detail) |*grouped| grouped.deinit();
        const file = if (detail) |grouped| grouped.file else try agent.session.fileUsageAt(gpa, io, path, cli.session_leaf);
        if (cli.mode == .json) {
            const json = if (detail) |grouped|
                try std.json.Stringify.valueAlloc(arena, grouped, .{})
            else
                try std.json.Stringify.valueAlloc(arena, file, .{});
            try tui.render.writeAll(io, json);
            try tui.render.writeAll(io, "\n");
        } else {
            const t = file.totals;
            const kinds = file.byKind;
            var cost_buf: [80]u8 = undefined;
            const cost = if (t.cost == .float) std.fmt.bufPrint(&cost_buf, "{d}", .{t.cost.float}) catch "out of range" else "unknown";
            try tui.render.printLine(io, try std.fmt.allocPrint(arena, "{s} ({s}): {d} entries; {d} native projections excluded\n" ++
                "Usage sources: assistant={d} tool={d} usage={d} compaction={d} branch_summary={d}\n" ++
                "Known tokens={d} (input={d} output={d} cache read={d} write={d}; complete={})\n" ++
                "Cost={s} ({s})", .{ if (file.scope == .ancestry) "Selected ancestry" else "Whole file", @tagName(file.format), file.entries, file.projectionEntries, kinds.assistant, kinds.toolResult, kinds.usage, kinds.compaction, kinds.branch_summary, t.tokens.total, t.tokens.input, t.tokens.output, t.tokens.cacheRead, t.tokens.cacheWrite, t.usageComplete, cost, @tagName(t.costBasis) }));
            if (detail) |grouped| try tui.render.modelUsage(io, grouped.byModel);
        }
        return;
    }

    if (cli.list_branches) |path| {
        if (cli.branch_tree) return listTree(gpa, io, path, cli.mode == .json);
        const leaves = try agent.session.listBranches(arena, io, path);
        for (leaves) |leaf| {
            if (cli.mode == .json) {
                try tui.render.writeAll(io, try std.json.Stringify.valueAlloc(arena, leaf, .{ .escape_unicode = true }));
                try tui.render.writeAll(io, "\n");
            } else {
                try tui.render.writeAll(io, if (leaf.active) "* " else "  ");
                try tui.render.printLine(io, try displayId(arena, leaf.entryId));
            }
        }
        return;
    }

    if (cli.archive_path) |input| {
        if (cli.messages.items.len != 1) return error.ExpectedSingleOutputPath;
        if (cli.convert_tree) {
            const target = try coding.pi_archive.convertTree(gpa, io, input, cli.messages.items[0]);
            try tui.render.printLine(io, switch (target) {
                .native => "Converted all supported message branches to native JSONL.",
                .pi_v3 => "Converted all message branches to Pi v3 JSONL.",
            });
            return;
        }
        const archive_stdout = cli.archiveStdout();
        if (archive_stdout and try Io.File.stdout().isTty(io)) return error.RedirectArchiveOutput;
        var archived = if (cli.export_archive_stdin)
            try readPipedExport(gpa, io, cli.session_leaf, archive_stdout and cli.export_html_stdout)
        else
            try agent.session.Session.loadAt(gpa, io, input, cli.session_leaf);
        defer archived.deinit();
        if (archive_stdout) {
            if (cli.export_html_stdout) {
                if (cli.export_omit_hidden_custom) {
                    try coding.export_html.writeStdoutOmittingHiddenCustom(gpa, io, &archived);
                } else try coding.export_html.writeStdout(gpa, io, &archived);
            } else if (cli.require_unprojected_jsonl) {
                if (cli.unprojected_entry) |id| {
                    try coding.pi_archive.writeUnprojectedBranchStdout(gpa, io, &archived, id);
                } else try coding.pi_archive.writeUnprojectedActiveStdout(gpa, io, &archived);
            } else try coding.pi_archive.writeActiveStdout(gpa, io, &archived, cli.export_omit_hidden_custom);
            return;
        }
        if (cli.export_archive_stdin and cli.export_html_stdout) {
            try coding.export_html.writePipedFile(gpa, io, &archived, cli.messages.items[0], cli.export_omit_hidden_custom);
            return tui.render.printLine(io, "Exported active branch as HTML.");
        }
        if (cli.require_unprojected_jsonl) {
            if (cli.unprojected_entry) |id| {
                try coding.pi_archive.writeUnprojectedBranchFile(gpa, io, &archived, cli.messages.items[0], id);
                return tui.render.printLine(io, "Exported selected ancestry in Pi v3 format.");
            }
            try coding.pi_archive.writeUnprojectedActiveFile(gpa, io, &archived, cli.messages.items[0]);
        } else if (cli.export_omit_hidden_custom) {
            try coding.pi_archive.writeFileOmittingHiddenCustom(gpa, io, &archived, cli.messages.items[0], null);
        } else if (!cli.export_archive_stdin) {
            try coding.pi_archive.writeNamedActiveFile(gpa, io, &archived, cli.messages.items[0]);
        } else try coding.pi_archive.writeFile(gpa, io, &archived, cli.messages.items[0]);
        try tui.render.printLine(io, "Exported active branch in Pi v3 format.");
        return;
    }

    // A mistyped input archive name must never fall through to a provider.
    // Legacy run-then-export is enabled only by an explicit -p/--print and
    // an HTML destination, not merely by receiving redirected stdin.
    if (cli.export_path) |ep| {
        const post_run = cli.print and (std.ascii.endsWithIgnoreCase(ep, ".html") or std.ascii.endsWithIgnoreCase(ep, ".htm"));
        if (!post_run) {
            const selector = cli.session != null or cli.continue_session;
            if (cli.messages.items.len > @as(usize, if (selector) 0 else 1) or cli.file_args.items.len > 0 or cli.prompt_templates.items.len > 0 or cli.print) return error.ConflictingExport;
            var named_archive: ?agent.session.Session = null;
            const input = if (selector) blk: {
                var profile = try coding.settings.loadMergeTrusted(gpa, io, agent_dir, cwd, cli.approve orelse false);
                defer profile.deinit(gpa);
                const dir = try config.sessionDirForCwd(arena, environ, cwd, cli.session_dir orelse config.sessionDirectoryEnv(environ) orelse profile.session_dir);
                if (cli.session) |name| {
                    const selected = try agent.session.loadNamedArchiveForExport(gpa, arena, io, dir, name, cli.session_leaf);
                    named_archive = selected.archive;
                    break :blk selected.path;
                }
                break :blk try agent.session.mostRecentSessionPathForCwd(arena, io, dir, cwd) orelse return error.NoSession;
            } else ep;
            const requested: ?[]const u8 = if (selector) ep else if (cli.messages.items.len == 1) cli.messages.items[0] else null;
            var archived = named_archive orelse try agent.session.Session.loadAt(gpa, io, input, cli.session_leaf);
            defer archived.deinit();
            if (cli.continue_session and !agent.session.sameProject(archived.cwd, cwd)) return error.SessionChanged;
            const output: []const u8 = if (requested) |path| blk: {
                if (std.ascii.endsWithIgnoreCase(path, ".jsonl")) {
                    if (cli.export_omit_hidden_custom) {
                        try coding.pi_archive.writeFileOmittingHiddenCustom(gpa, io, &archived, path, null);
                    } else if (!selector and cli.session_leaf != null and !cli.resume_session) {
                        try coding.pi_archive.writeNamedActiveFile(gpa, io, &archived, path);
                    } else try coding.pi_archive.writeFile(gpa, io, &archived, path);
                } else try coding.export_html.writeFile(gpa, io, &archived, input, path);
                break :blk path;
            } else try coding.export_html.writeArchiveDefaultFile(gpa, io, &archived, input);
            defer if (requested == null) gpa.free(output);
            try tui.render.printLine(io, try std.fmt.allocPrint(arena, "Exported to: {s}", .{output}));
            return;
        }
        try coding.export_html.checkPrintDestination(io, ep);
    }

    // Informational and archive modes above, as well as the saved picker,
    // keep their existing dispositions. Normalize launch titles before
    // opening a normal text session or resolving model and credential inputs.
    var launch_title_storage: [launch_title_max_bytes]u8 = undefined;
    const ordinary_title_launch = cli.mode == .text and !cli.no_session and cli.export_path == null and
        !cli.list_sessions and !cli.resume_session and cli.fork == null and cli.session_leaf == null;
    if (ordinary_title_launch) {
        if (cli.name) |name| cli.name = try normalizeLaunchName(name, &launch_title_storage);
    }

    // Noninteractive sessions cannot grant trust on the user's behalf.
    const trust_project = cli.approve orelse false;

    // Settings
    var settings = try coding.settings.loadMergeTrusted(gpa, io, agent_dir, cwd, trust_project);
    defer settings.deinit(gpa);

    const session_dir = try config.sessionDirForCwd(arena, environ, cwd, cli.session_dir orelse config.sessionDirectoryEnv(environ) orelse settings.session_dir);
    // Keep the positional arguments separate from the first prompt's
    // stdin, attachments and legacy template prefixes in sequence mode.
    const sequence: []const []const u8 = if (cli.prompt_sequence) cli.messages.items else &.{};
    if (cli.prompt_sequence) cli.messages = .empty;
    var stdin_buf: [8192]u8 = undefined;
    var stdin_reader: Io.File.Reader = .init(.stdin(), io, &stdin_buf);
    const input_terminal = Io.File.stdin().isTty(io) catch |err| blk: {
        if (cli.mode != .rpc and !cli.interactive) return err;
        break :blk false;
    };
    const output_terminal = Io.File.stdout().isTty(io) catch false;
    const explicit_print = cli.print and !cli.prompt_sequence;
    const redirected = redirectMode(input_terminal, output_terminal, cli.interactive or cli.mode == .rpc);
    const interactive_terminal = input_terminal and output_terminal and
        !std.mem.eql(u8, environ.get("TERM") orelse "", "dumb");
    if (alias_launch_model != null and (!interactive_terminal or environ.get("SSH_CONNECTION") != null or
        environ.get("SSH_CLIENT") != null or environ.get("SSH_TTY") != null))
        return error.ModelAliasRequiresForeground;
    const fullscreen = interactive_terminal and (cli.tui_mode orelse settings.tui_mode) == .fullscreen;
    const keybindings_source = try tui.keys.Source.choose(arena, cli.keybindings, agent_dir, fullscreen);
    var console_buffer: [4096]u8 = undefined;
    var wide_console = tui.input.consoleReader(&console_buffer);
    const prompt_reader = if (wide_console) |*reader| reader else &stdin_reader.interface;
    var confirmed_title_id: ?[]const u8 = null;
    if (cli.list_sessions or cli.resume_session) {
        var parent_hints: agent.session.PickerParentHints = .{};
        const sessions = if (cli.search_sessions != null or cli.session_previews) blk: {
            const discovery_options: agent.discovery.Options = .{
                .query = cli.search_sessions,
                .preview = cli.session_previews,
                .mode = if (cli.selector_query) .selector else .literal,
                .order = if (cli.session_relevance) .relevance else .recent,
                .named_only = cli.named_only,
            };
            var results = if (cli.mode == .text and cli.list_sessions and !cli.resume_session and cli.session_previews)
                try agent.discovery.searchTextListing(gpa, io, session_dir, cwd, discovery_options)
            else
                try agent.discovery.search(gpa, io, session_dir, cwd, discovery_options);
            errdefer results.deinit();
            if (results.skipped != 0 or results.truncated) {
                std.debug.print("pi: partial session scan: {d} examined, {d} skipped, limit reached: {any}\n", .{
                    results.scanned, results.skipped, results.truncated,
                });
            }
            break :blk results.entries;
        } else if (fullscreen and cli.resume_session and !cli.list_sessions and cli.mode != .json)
            try agent.session.listPickerSessions(gpa, io, session_dir, cwd, &parent_hints)
        else
            try agent.session.listSessionsForCwd(gpa, io, session_dir, cwd);
        defer agent.session.freeSessions(gpa, sessions);
        defer parent_hints.deinit(gpa);
        const list_only = cli.list_sessions or sessions.len == 0 or cli.mode == .json or redirected != .none;
        if (list_only) {
            try printSessions(gpa, io, sessions, cli.mode == .json);
            if (cli.resume_session and sessions.len > 0 and (cli.messages.items.len != 0 or cli.file_args.items.len != 0)) return error.SessionSelectionRequiresInteractive;
            return;
        }
        const title_scope: ?coding.pickers.SavedTitleScope = if (!cli.no_session and fullscreen and
            environ.get("SSH_CONNECTION") == null and environ.get("SSH_CLIENT") == null and environ.get("SSH_TTY") == null and
            environ.get("TMUX") == null and environ.get("STY") == null)
            .{ .dir = session_dir, .cwd = cwd }
        else
            null;
        const choice = try selectSession(gpa, io, prompt_reader, sessions, &parent_hints, fullscreen, keybindings_source, title_scope) orelse return;
        const selected_row = sessions[choice];
        cli.session = try arena.dupe(u8, selected_row.path);
        // A forced plain reader can select from a pipe. Normalize only after
        // a real TTY confirmation, before model, credentials or Store work.
        if (cli.resume_session and cli.mode == .text and !cli.no_session and input_terminal and output_terminal and
            cli.export_path == null and cli.fork == null and cli.session_leaf == null)
        {
            if (cli.name) |name| cli.name = try normalizeLaunchName(name, &launch_title_storage);
        }
        if (cli.resume_session and cli.name != null and cli.mode == .text and !cli.no_session and
            cli.export_path == null and cli.fork == null and cli.session_leaf == null)
        {
            confirmed_title_id = try arena.dupe(u8, selected_row.id);
        }
    } else if (redirected == .output_only) {
        // A pipeline such as pi "question" > answer.txt is one-shot. Never
        // read or consume a user's terminal just because stdout is redirected.
        cli.print = true;
    } else if (redirected == .pipe_input) {
        cli.print = true;
        // Zig 0.16 reports StreamTooLong when the limit is reached.
        const text = try stdin_reader.interface.allocRemaining(arena, .limited(PromptBudget.max_bytes + 1));
        if (!std.unicode.utf8ValidateSlice(text) or std.mem.indexOfScalar(u8, text, 0) != null) return error.BinaryInputNotSupported;
        if (text.len > 0) try cli.messages.insert(arena, 0, text);
    }

    // Catalogs are opt-in data, not credential or command sources. Only
    // an explicit CLI provider can select a configured custom destination.
    const native_ant_ling = try ai.ant_ling.explicitProvider(cli.provider);
    const catalog = try coding.models.Catalog.load(arena, io, cli.models_file);
    if (cli.provider) |p| cli.provider = catalog.providerName(p) orelse return error.UnknownProvider;
    if (native_ant_ling) {
        if (cli.model) |model_id| cli.model = (try ai.ant_ling.cliModel(model_id)).id();
    } else if (cli.model) |model_id| {
        const known_full_id = if (cli.provider) |p| catalog.treatsAsLocalId(p, model_id) else false;
        if (!known_full_id) if (catalog.qualified(model_id)) |ref| {
            if (cli.provider) |p| if (!std.mem.eql(u8, p, ref.provider)) return error.ProviderMismatch;
            if (ai.ant_ling.matchesName(ref.provider) and ai.ant_ling.TextModel.fromId(ref.id) != null)
                return error.AntLingRequiresExplicitProvider;
            cli.provider = ref.provider;
            cli.model = ref.id;
        };
    }
    const chosen_provider = cli.provider orelse settings.provider orelse environ.get(config.ENV_PROVIDER);
    const endpoint = if (native_ant_ling) null else if (chosen_provider) |p| catalog.endpointFor(p) else null;
    if (chosen_provider) |p| if (catalog.providerName(p) == null) return error.UnknownProvider;
    if (endpoint != null and cli.provider == null) return error.CustomProviderRequiresExplicitSelection;
    if (endpoint) |ep| {
        if (ai.ant_ling.matchesName(ep.provider) and
            std.ascii.eqlIgnoreCase(cli.key_env orelse "", ai.ant_ling.credential_env)) return error.AntLingRequiresCanonicalEndpoint;
        if (cli.base_url != null or cli.api != null) return error.ConflictingEndpoint;
    }
    var provider = if (endpoint) |ep| ep.backend else ai.resolveProvider(chosen_provider, environ);
    if (cli.mock_script == null) cli.mock_script = environ.get(config.ENV_MOCK_SCRIPT);
    if (native_ant_ling) {
        const gate: ai.ant_ling.Launch = .{
            .offline = cli.offline or cli.mock_script != null,
            .endpoint_override = cli.base_url != null,
            .tools_disabled = cli.no_tools or cli.no_builtin_tools,
            .tools_requested = cli.tools != null,
            .rpc_shell = cli.rpc_shell,
            .output_cap = cli.max_output_tokens != null or settings.max_output_tokens != null,
        };
        try gate.validate();
    }
    if (cli.mock_script != null) provider = .mock;
    if (provider == .ant_ling and !native_ant_ling) return error.AntLingRequiresExplicitProvider;
    if ((cli.offline or provider == .mock) and cli.mock_script == null) return error.ExpectedMockScript;
    const deepseek_text = provider == .deepseek;
    const scoped_responses = provider.scopedTextResponses();
    const scoped_text = provider.scopedText() and !deepseek_text;
    if (deepseek_text and cli.provider == null) return error.DeepSeekRequiresExplicitSelection;
    if (deepseek_text and !cli.no_tools and !cli.no_builtin_tools) return error.DeepSeekTextRequiresNoTools;
    if (scoped_text and cli.provider == null) return error.ProviderRequiresExplicitSelection;
    if (scoped_text and !cli.no_tools and !cli.no_builtin_tools) return error.ProviderTextRequiresNoTools;

    const vendor = if (provider == .mock) provider.name() else if (endpoint) |ep| ep.provider else provider.name();
    var provider_name: ?[]const u8 = vendor;
    const available = if (native_ant_ling) try coding.models.nativeAntLingModels(arena) else try catalog.providerModels(arena, vendor);
    const has_custom = endpoint != null and provider != .mock;
    const custom_base = if (endpoint) |ep| ep.base else cli.base_url orelse if (provider == .openai) environ.get(config.ENV_OPENAI_BASE) else null;
    const responses_api = if (endpoint) |ep| std.mem.eql(u8, ep.api, "openai-responses") else if (cli.api) |api| blk: {
        if (provider == .deepseek) {
            if (!std.mem.eql(u8, api, "openai-completions")) return error.DeepSeekTextRequiresChatCompletions;
            break :blk false;
        }
        if (scoped_responses) {
            if (!std.mem.eql(u8, api, "openai-responses")) return error.ProviderTextRequiresResponses;
            break :blk true;
        }
        if (scoped_text) {
            if (!std.mem.eql(u8, api, "openai-completions")) return error.ProviderTextRequiresChatCompletions;
            break :blk false;
        }
        if (provider != .openai) return error.ProviderMismatch;
        if (std.mem.eql(u8, api, "openai-responses")) break :blk true;
        if (std.mem.eql(u8, api, "openai-completions")) break :blk false;
        return error.UnknownApi;
    } else scoped_responses or (custom_base == null and !provider.scopedTextChat());
    const responses_cutoff_cap: ?usize = cap: {
        if (!cli.report_output_cutoff or provider != .openai or !responses_api or has_custom or cli.offline or
            custom_base != null or cli.models_file != null or cli.mode != .text or !cli.print or
            cli.stream or cli.verbose or cli.event_format != null or cli.rpc_shell or cli.name != null or
            !std.mem.eql(u8, cli.provider orelse "", "openai") or
            !std.mem.eql(u8, cli.api orelse "", "openai-responses")) break :cap null;
        const limit = cli.max_output_tokens orelse break :cap null;
        break :cap if (limit != 0) limit else null;
    };
    const messages_cutoff_cap: ?usize = messages_limit: {
        if (!cli.report_output_cutoff or provider != .anthropic or cli.api != null or has_custom or cli.offline or
            custom_base != null or cli.models_file != null or cli.mode != .text or !cli.print or
            cli.stream or cli.verbose or cli.event_format != null or cli.rpc_shell or cli.name != null or
            !std.mem.eql(u8, cli.provider orelse "", "anthropic")) break :messages_limit null;
        const limit = cli.max_output_tokens orelse break :messages_limit null;
        break :messages_limit if (limit != 0) limit else null;
    };
    const google_cutoff_cap: ?usize = google_limit: {
        if (!cli.report_output_cutoff or provider != .google or cli.api != null or has_custom or cli.offline or
            custom_base != null or cli.models_file != null or cli.mode != .text or !cli.print or
            cli.stream or cli.verbose or cli.event_format != null or cli.rpc_shell or cli.name != null or
            !std.mem.eql(u8, cli.provider orelse "", "google")) break :google_limit null;
        const limit = cli.max_output_tokens orelse break :google_limit null;
        break :google_limit if (limit != 0) limit else null;
    };
    const non_chat_cutoff = responses_cutoff_cap != null or messages_cutoff_cap != null or google_cutoff_cap != null;
    if (cli.report_output_cutoff and !non_chat_cutoff and
        (provider != .openai or responses_api or has_custom or cli.offline or
            !std.mem.eql(u8, cli.provider orelse "", "openai") or
            !std.mem.eql(u8, cli.api orelse "", "openai-completions"))) return error.ExpectedChatOutputCutoff;
    if (alias_launch_model != null) try checkAliasNativeRoute(provider, responses_api, endpoint != null, custom_base, cli.offline);
    const prefer_native_responses_sse = try settings.provider_transport.useNativeResponsesSse(
        provider == .openai and responses_api and !has_custom and custom_base == null and cli.models_file == null,
        (cli.no_tools or cli.no_builtin_tools) and cli.tools == null and !cli.rpc_shell,
    );
    if (responses_cutoff_cap != null and prefer_native_responses_sse) return error.ExpectedChatOutputCutoff;
    const api_name: []const u8 = switch (provider) {
        .mock => "mock",
        .openai => if (responses_api) "openai-responses" else "openai-completions",
        .deepseek, .cerebras, .nvidia, .openrouter, .huggingface, .fireworks, .together, .vercel_ai_gateway, .opencode, .xiaomi, .baseten, .minimax, .ant_ling => "openai-completions",
        .xai => "openai-responses",
        .anthropic => "anthropic-messages",
        .google => "google-generative-ai",
    };
    for (available) |*item| {
        // A user-supplied URL may use the same IDs but has no obligation
        // to implement the first-party provider's prices or capabilities.
        if (custom_base != null and !has_custom) item.* = .{ .provider = item.provider, .id = item.id, .name = item.name };
        item.api = api_name;
        if (!has_custom and provider.scopedText()) {
            item.input = &.{"text"};
            item.reasoning = false;
        }
    }
    const patterns = cli.models orelse settings.enabled_models;
    const choices = try coding.models.scope(arena, available, patterns);
    const scoped = if (patterns) |items| items.len != 0 else false;
    const selected_id = cli.model orelse if (has_custom or scoped)
        choices[0].model.id
    else
        settings.model orelse environ.get(config.ENV_MODEL) orelse ai.providers.defaultModel(provider);
    const ref = if (native_ant_ling)
        coding.models.Reference{ .id = (try ai.ant_ling.cliModel(selected_id)).id() }
    else if (coding.models.find(available, selected_id) != null)
        coding.models.Reference{ .id = selected_id }
    else
        coding.models.reference(selected_id);
    try coding.models.validateId(ref.id);
    if (has_custom and coding.models.find(available, ref.id) == null) return error.UnknownCustomModel;
    if (deepseek_text and coding.models.find(available, ref.id) == null) return error.UnknownDeepSeekModel;
    if (scoped_text and coding.models.find(available, ref.id) == null) return error.UnknownProviderTextModel;
    if (alias_launch_model) |granted| {
        if (!std.mem.eql(u8, granted, ref.id) or !catalog.includesModel(vendor, granted))
            return error.ModelAliasRequiresExplicitPhysicalModel;
        for (choices) |choice| {
            if (std.mem.eql(u8, choice.model.id, granted)) break;
        } else return error.AliasTargetNotAdmitted;
    }
    var model: ?[]const u8 = ref.id;
    var scoped_thinking: ?[]const u8 = null;
    for (choices) |choice| {
        if (std.mem.eql(u8, choice.model.id, ref.id)) {
            scoped_thinking = choice.thinking;
            break;
        }
    }
    if (deepseek_text) {
        const requested = cli.thinking orelse ref.thinking orelse scoped_thinking orelse "off";
        if (!std.mem.eql(u8, requested, "off")) return error.DeepSeekTextRequiresThinkingOff;
        cli.thinking = "off";
    } else if (scoped_text) {
        const requested = cli.thinking orelse ref.thinking orelse scoped_thinking orelse "off";
        if (!std.mem.eql(u8, requested, "off")) return error.ProviderTextRequiresThinkingOff;
        cli.thinking = "off";
    } else {
        cli.thinking = cli.thinking orelse ref.thinking orelse scoped_thinking orelse
            settings.preference(vendor, ref.id).thinking orelse settings.thinking;
    }

    if (provider != .mock) {
        if (custom_base) |base| try coding.models.validateBase(base);
        if (cli.key_env != null and cli.provider == null) return error.KeyVariableRequiresExplicitProvider;
        if (cli.key_env != null and custom_base != null and !has_custom and cli.base_url == null) return error.KeyVariableRequiresExplicitBase;
    }
    const explicit_key = if (provider == .mock)
        null
    else if (native_ant_ling)
        try ai.ant_ling.explicitKey(environ, cli.key_env, cli.api_key != null)
    else if (cli.key_env) |name|
        environ.get(name) orelse return error.MissingKeyVariable
    else
        cli.api_key;
    if (provider != .mock and custom_base != null and explicit_key == null) return error.CustomBaseRequiresExplicitKey;
    var api_key = if (provider == .mock) null else ai.resolveApiKey(provider, explicit_key, environ);
    // credentials file fallback
    if (provider != .mock and api_key == null and agent_dir != null) {
        const key_name: ?[]const u8 = switch (provider) {
            .openai => "OPENAI_API_KEY",
            .anthropic => "ANTHROPIC_API_KEY",
            .google => "GOOGLE_API_KEY",
            .deepseek => config.ENV_DEEPSEEK_KEY,
            .cerebras => config.ENV_CEREBRAS_KEY,
            .nvidia => config.ENV_NVIDIA_KEY,
            .openrouter => config.ENV_OPENROUTER_KEY,
            .xai => config.ENV_XAI_KEY,
            .huggingface => config.ENV_HF_TOKEN,
            .fireworks => config.ENV_FIREWORKS_KEY,
            .together => config.ENV_TOGETHER_KEY,
            .vercel_ai_gateway => config.ENV_AI_GATEWAY_KEY,
            .opencode => config.ENV_OPENCODE_KEY,
            .xiaomi => config.ENV_XIAOMI_KEY,
            .baseten => config.ENV_BASETEN_KEY,
            .minimax => config.ENV_MINIMAX_KEY,
            .mock => "PI_API_KEY",
            .ant_ling => null,
        };
        if (key_name) |name| if (try coding.settings.loadCredential(arena, io, agent_dir.?, name)) |k| {
            api_key = k;
        };
    }

    const base_url = custom_base orelse ai.providers.defaultBaseUrl(provider);

    if (api_key) |key| if (std.mem.trim(u8, key, " \t\r\n").len == 0) return error.EmptyApiKey;

    // The original input is not necessarily the save path (e.g. --no-session
    // or a foreign input). Retain it only for explicit print-and-export.
    var opened_export_input: ?[]u8 = null;
    defer if (opened_export_input) |path| gpa.free(path);

    // A forced interactive reader can confirm a saved row from redirected
    // input. Keep prior startup refusals, then normalize before admitting the
    // selected archive to the Store. Real TTY choices were handled earlier.
    if (cli.resume_session and cli.interactive and cli.mode == .text and cli.session != null and
        (!input_terminal or !output_terminal) and !cli.no_session and
        cli.export_path == null and cli.fork == null and cli.session_leaf == null)
    {
        if (cli.name) |name| cli.name = try normalizeLaunchName(name, &launch_title_storage);
    }

    // A bare title selector names existing history, not a new path or ID.
    const titled_existing_source = ordinary_title_launch and cli.name != null and (if (cli.session) |source|
        std.mem.indexOfAny(u8, source, "/\\") == null and !std.mem.endsWith(u8, source, ".jsonl")
    else
        false);
    const titled_saved_source: ?TitledSavedSource = if (titled_existing_source)
        try resolveTitledSavedSource(gpa, arena, io, session_dir, cwd, cli.session.?)
    else
        null;

    // Pass the catalogue's explicit path and exact ID so Store does not
    // resolve a bare selector again or adopt a different archive.
    const selection: agent.session.Store.Selection = .{
        .source = if (titled_saved_source) |picked| picked.path else cli.session,
        .session_id = cli.session_id,
        .leaf_id = cli.session_leaf,
        .fork_source = cli.fork,
        .latest = cli.continue_session,
        .require_existing = cli.resume_session or titled_existing_source,
        .project_only = cli.resume_session or titled_existing_source,
        .expected_source_id = if (titled_saved_source) |picked| picked.id else confirmed_title_id,
        .persist = !cli.no_session,
        .defer_generated_title_only = ordinary_title_launch,
        .selected_input = if (cli.export_path != null) &opened_export_input else null,
    };
    var store = if (cli.mode == .rpc)
        try agent.session.Store.openRpc(gpa, io, cwd, session_dir, selection)
    else
        try agent.session.Store.open(gpa, io, cwd, session_dir, selection);
    defer store.deinit();
    const sess = &store.session;
    if (titled_saved_source) |picked| try verifyTitledSavedSource(&store, picked);

    if (cli.export_path) |ep|
        try coding.export_html.checkPrintSessionDestination(gpa, io, &store, opened_export_input, ep);

    if (cli.name) |n| {
        // An unchanged effective title on our clean existing native file
        // can skip dirtying it, but the admitted bytes must still match.
        const same_stored_title = cli.mode == .text and !cli.print and !cli.no_session and
            cli.session_leaf == null and cli.export_path == null and cli.fork == null and
            store.exists and store.path != null and !sess.foreign_source and !sess.dirty and
            sess.saved_hash != null and std.mem.eql(u8, n, sess.name) and agent.session.validLabel(n);
        if (same_stored_title) {
            try store.ensureCurrent(io);
        } else {
            try sess.setName(n);
            const explicit_slot = cli.session_id != null or (if (cli.session) |source|
                std.mem.indexOfAny(u8, source, "/\\") != null or std.mem.endsWith(u8, source, ".jsonl")
            else
                false);
            if (ordinary_title_launch and explicit_slot and store.path != null and !store.exists and
                sess.saved_hash == null and sess.parent_session == null and sess.tip_id == null and sess.entries.items.len == 0)
            {
                // A new explicit slot uses the same deferred first save as a generated slot.
                store.defer_generated_title_only = true;
            }
        }
    }

    // Tool filter (--no-builtin-tools disables the built-in suite)
    const selected = settings.tools orelse &coding.settings.default_tools;
    const tool_filter = agent.tools.ToolFilter{
        .allow = if (cli.tools) |names| try coding.settings.resolveTools(arena, selected, names) else selected,
        .exclude = cli.exclude_tools,
        .no_tools = cli.no_tools or cli.no_builtin_tools,
        .read_only = cli.read_only,
    };

    const project_package_palette_filters =
        trust_project and cli.project_package_member_filters and cli.package_themes and !cli.no_themes;
    var snapshot = try coding.resources.Snapshot.load(gpa, io, cwd, agent_dir, .{
        .trusted = trust_project,
        .no_context_files = cli.no_context_files,
        .no_skills = cli.no_skills,
        .skill_reader = if (tool_filter.isEnabled("read")) .read else if (tool_filter.isEnabled("bash")) .bash else null,
        .no_prompt_templates = cli.no_prompt_templates,
        .project_package_member_filters = cli.project_package_member_filters,
        .project_package_palette_filters = project_package_palette_filters,
        .prefer_configured_resources = cli.prefer_configured_resources,
        .skill_args = cli.skills.items,
        .template_args = cli.prompt_templates.items,
        .system_prompt = cli.system_prompt,
        .append_system = cli.append_system_prompt.items,
        .no_default_append_system_prompt = cli.no_default_append_system_prompt,
    });
    defer snapshot.deinit();
    var owned_system: ?[]u8 = try snapshot.systemPrompt(gpa, cli.thinking);
    defer if (owned_system) |p| gpa.free(p);
    var owned_context: ?[]u8 = null;
    defer if (owned_context) |p| gpa.free(p);

    const fresh_collected_print = explicit_print and cli.mode == .text and !cli.stream and !cli.verbose and
        cli.no_session and cli.name == null and cli.session == null and cli.session_id == null and
        cli.session_leaf == null and cli.fork == null and !cli.continue_session and !cli.resume_session and
        !cli.report_output_cutoff and cli.prompt_templates.items.len == 0 and cli.skills.items.len == 0 and
        cli.system_prompt == null and cli.append_system_prompt.items.len == 0 and
        cli.tools == null and !(cli.approve orelse false);
    const EmptyPrintFile = struct {
        label: []const u8,
        literal: ?[]const u8 = null,

        fn asciiLine(text: []const u8) bool {
            for (text) |byte| if (byte < ' ' or byte > '~') return false;
            return true;
        }
    };
    var empty_print_file: ?EmptyPrintFile = null;

    // Explicit attachments must not silently disappear.
    const block_images = cli.no_images or settings.block_images or provider.scopedText();
    const model_blocks_images = coding.models.blocksImages(available, ref.id);
    var text_budget = PromptBudget{};
    for (cli.messages.items) |piece| try text_budget.add(piece.len);
    for (sequence) |piece| try text_budget.add(piece.len);
    var pictures: ai.images.Builder = .{
        .local_png_resize_allocator = if (settings.resize_explicit_png) gpa else null,
    };
    for (cli.file_args.items) |fp| {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const located = try agent.tool_path.existing(scratch.allocator(), io, cwd, config.homeDir(environ), fp);
        const data = try std.Io.Dir.cwd().readFileAlloc(io, located.full, arena, .limited(ai.images.max_file_bytes + 1));
        if (ai.images.identify(data) != null) {
            if (block_images or model_blocks_images) return error.ImagesBlocked;
            try pictures.add(arena, data);
            continue;
        }
        if (!std.unicode.utf8ValidateSlice(data) or std.mem.indexOfScalar(u8, data, 0) != null) return error.BinaryAttachmentNotSupported;
        try text_budget.add("File :\n".len + located.spelling.len + data.len);
        const labeled = try std.fmt.allocPrint(arena, "File {s}:\n{s}", .{ located.spelling, data });
        if (fresh_collected_print and cli.file_args.items.len == 1 and data.len == 0 and
            EmptyPrintFile.asciiLine(located.spelling) and
            std.ascii.eqlIgnoreCase(std.fs.path.extension(located.spelling), ".txt"))
        {
            if (cli.messages.items.len == 0) {
                empty_print_file = .{ .label = labeled };
            } else if (cli.messages.items.len == 1) {
                const literal = cli.messages.items[0];
                const trimmed = std.mem.trim(u8, literal, " ");
                if (trimmed.len != 0 and trimmed[0] != '/' and EmptyPrintFile.asciiLine(literal))
                    empty_print_file = .{ .label = labeled, .literal = literal };
            }
        }
        try cli.messages.append(arena, labeled);
    }

    const initial_template_at_front = try appendInitialTemplates(
        arena,
        &snapshot,
        cli.prompt_templates.items,
        model orelse "",
        vendor,
        &cli.messages,
        &text_budget,
    );
    if (cli.prompt_sequence) try cli.messages.append(arena, sequence[0]);
    try text_budget.add(cli.messages.items.len -| 1); // Join separators.

    if (pictures.items.items.len != 0 and cli.messages.items.len == 0) try cli.messages.append(arena, "Describe the attached image(s).");
    var shell_env = if (tool_filter.isEnabled("bash")) try agent.tools.shellEnvironment(gpa, environ) else null;
    defer if (shell_env) |*env| env.deinit();
    if (shell_env) |*env| {
        if (cli.key_env) |name| _ = env.swapRemove(name);
    }
    const max_turns = cli.max_turns orelse settings.max_turns;
    if (cli.retries) |n| {
        settings.retry.enabled = n != 0;
        settings.retry.max_retries = n;
    }
    if (cli.retry_delay_ms) |delay| settings.retry.base_delay_ms = delay;

    const first_text_retry: ?ai.transport.ProviderRetryPolicy = retry: {
        // Only an explicitly named built-in collected Chat route, one
        // user-supplied text prompt, and no retained session/tool/media state.
        const eligible = cli.print and !cli.interactive and !cli.stream and !cli.prompt_sequence and
            cli.mode == .text and cli.event_format == null and cli.no_session and !cli.continue_session and
            !cli.resume_session and cli.session == null and cli.session_id == null and cli.fork == null and
            cli.export_path == null and cli.no_tools and cli.no_images and cli.no_context_files and
            cli.no_prompt_templates and cli.prompt_templates.items.len == 0 and cli.skills.items.len == 0 and
            cli.file_args.items.len == 0 and pictures.items.items.len == 0 and cli.messages.items.len == 1 and
            cli.mock_script == null and !cli.offline;
        const canonical = provider == .openai and !responses_api and !has_custom and custom_base == null and cli.models_file == null and
            std.mem.eql(u8, cli.provider orelse "", "openai") and std.mem.eql(u8, cli.api orelse "", "openai-completions");
        if (!eligible or !canonical or max_turns < 2) break :retry null;
        switch (settings.provider_retry.admit(.{
            .origin = .explicit_cli_single_text,
            .route = .exact_builtin_stateless_text,
            .history = .fresh_no_session,
            .media = .text_only,
            .tools = .explicitly_disabled,
            .agent_retry = if (settings.retry.enabled and settings.retry.max_retries > 0) .active else .disabled,
            .handling = .before_request,
        })) {
            .not_requested, .unsupported_request => break :retry null,
            .agent_retries_enabled => return error.ProviderRetryRequiresNoAgentRetries,
            .one_shot => |budget| {
                if (budget.total_wait_limit_ms != ai.transport.max_provider_retry_wait_ms) break :retry null;
                break :retry .{
                    .max_retries = @min(budget.max_retries, max_turns - 1),
                    .max_retry_delay_ms = budget.server_delay_limit_ms orelse 0,
                };
            },
        }
    };

    const cutoff_buffer: []u8 = if (cli.report_output_cutoff and !non_chat_cutoff and !cli.stream)
        try gpa.alloc(u8, ai.wire.ChatOutputCutoff.max_collected_bytes)
    else
        &.{};
    defer if (cutoff_buffer.len != 0) {
        @memset(cutoff_buffer, 0);
        gpa.free(cutoff_buffer);
    };
    var output_cutoff: ai.wire.ChatOutputCutoff = .{ .buffer = cutoff_buffer };

    // Model client storage (fields remain live so /model can mutate `.model`)
    var mock_storage: ?ai.mock.MockModel = null;
    defer if (mock_storage) |*m| m.deinit(gpa);
    var openai_storage: ?ai.openai.OpenAIClient = null;
    var anthropic_storage: ?ai.anthropic.AnthropicClient = null;
    var google_storage: ?ai.google.GoogleClient = null;
    var active_model_field: ?*[]const u8 = null;
    var output_field: ?*?usize = null;
    var input_field: ?*ai.transport.InputLimits = null;
    var model_display_owned: bool = false;
    defer if (model_display_owned) gpa.free(model.?);

    const client: ai.ModelClient = blk: {
        if (cli.mock_script) |path| {
            const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(4 * 1024 * 1024 + 1));
            defer gpa.free(raw);
            mock_storage = try ai.mock.MockModel.loadFromJson(gpa, raw);
            break :blk mock_storage.?.client();
        } else if (provider == .anthropic) {
            const key = api_key orelse {
                try tui.render.printLine(io, "error: set ANTHROPIC_API_KEY or --api-key (or --mock-script)");
                std.process.exit(2);
            };
            anthropic_storage = .{
                .gpa = gpa,
                .io = io,
                .api_key = key,
                .base_url = base_url,
                .model = model.?,
                .http_idle_timeout_ms = settings.http_idle_timeout_ms,
            };
            active_model_field = &anthropic_storage.?.model;
            output_field = &anthropic_storage.?.max_output_tokens;
            input_field = &anthropic_storage.?.input_limits;
            break :blk anthropic_storage.?.client();
        } else if (provider == .google) {
            const key = api_key orelse {
                try tui.render.printLine(io, "error: set GOOGLE_API_KEY or GEMINI_API_KEY or --api-key");
                std.process.exit(2);
            };
            google_storage = .{
                .gpa = gpa,
                .io = io,
                .api_key = key,
                .base_url = base_url,
                .model = model.?,
                .http_idle_timeout_ms = settings.http_idle_timeout_ms,
            };
            active_model_field = &google_storage.?.model;
            output_field = &google_storage.?.max_output_tokens;
            input_field = &google_storage.?.input_limits;
            break :blk google_storage.?.client();
        } else if (api_key) |key| {
            openai_storage = if (native_ant_ling)
                try ai.openai.OpenAIClient.forAntLing(gpa, io, .{
                    .api_key = key,
                    .model = model.?,
                    .http_idle_timeout_ms = settings.http_idle_timeout_ms,
                })
            else
                .{
                    .api = if (responses_api) .responses else .chat,
                    .deepseek_text = deepseek_text,
                    .scoped_text = scoped_text and !scoped_responses,
                    .scoped_responses_text = scoped_responses,
                    .scoped_completion_limit = provider == .cerebras or provider == .minimax,
                    .scoped_mimo_text = provider == .xiaomi,
                    .gpa = gpa,
                    .io = io,
                    .api_key = key,
                    .base_url = base_url,
                    .model = model.?,
                    .http_idle_timeout_ms = settings.http_idle_timeout_ms,
                    .first_text_retry = first_text_retry,
                    .prefer_native_responses_sse = prefer_native_responses_sse,
                    .output_cutoff = if (cli.report_output_cutoff and responses_cutoff_cap == null) &output_cutoff else null,
                };
            active_model_field = &openai_storage.?.model;
            output_field = &openai_storage.?.max_output_tokens;
            input_field = &openai_storage.?.input_limits;
            break :blk openai_storage.?.client();
        } else {
            try tui.render.printLine(io, if (deepseek_text)
                "error: set DEEPSEEK_API_KEY or --api-key to use the explicit DeepSeek text route."
            else if (provider == .cerebras)
                "error: set CEREBRAS_API_KEY or --api-key to use the explicit Cerebras text route."
            else if (provider == .nvidia)
                "error: set NVIDIA_API_KEY or --api-key to use the explicit NVIDIA NIM text route."
            else if (provider == .openrouter)
                "error: set OPENROUTER_API_KEY or --api-key to use the explicit OpenRouter text route."
            else if (provider == .xai)
                "error: set XAI_API_KEY or --api-key to use the explicit xAI text route."
            else if (provider == .huggingface)
                "error: set HF_TOKEN or --api-key to use the explicit Hugging Face Inference Providers text route."
            else if (provider == .fireworks)
                "error: set FIREWORKS_API_KEY or --api-key to use the explicit Fireworks text route."
            else if (provider == .together)
                "error: set TOGETHER_API_KEY or --api-key to use the explicit Together text route."
            else if (provider == .vercel_ai_gateway)
                "error: set AI_GATEWAY_API_KEY or --api-key to use the explicit Vercel AI Gateway text route."
            else if (provider == .opencode)
                "error: set OPENCODE_API_KEY or --api-key to use the explicit OpenCode Console pay-as-you-go text route."
            else if (provider == .xiaomi)
                "error: set XIAOMI_API_KEY or --api-key to use the explicit Xiaomi MiMo pay-as-you-go text route."
            else if (provider == .baseten)
                "error: set BASETEN_API_KEY or --api-key to use the explicit Baseten Model API text route."
            else if (provider == .minimax)
                "error: set MINIMAX_API_KEY or --api-key to use the explicit MiniMax Global text route."
            else
                "error: no model configured. Set OPENAI_API_KEY / ANTHROPIC_API_KEY / GOOGLE_API_KEY or --mock-script.");
            try tui.render.printLine(io, "See `pi --help`.");
            std.process.exit(2);
        }
    };

    // Mutable agent config so /reload can update prompts for subsequent turns
    var agent_cfg = agent.AgentConfig{
        .api = api_name,
        .model = model,
        .provider = vendor,
        .max_turns = max_turns,
        .retry = settings.retry,
        .request_timeout_ms = cli.request_timeout_ms orelse settings.provider_timeout_ms,
        .interruptible_requests = cli.rpc_async,
        .auto_compact = cli.auto_compact orelse settings.auto_compaction,
        .compaction = settings.compaction,
        .system_prompt = owned_system.?,
        .context_prompt = snapshot.context_prompt,
        .tool_filter = tool_filter,
        .input_images = pictures.items.items,
        .block_images = block_images,
        .model_blocks_images = model_blocks_images,
        .tool_home = config.homeDir(environ),
        .fuzzy_edits = cli.fuzzy_edits,
        .shell_env = if (shell_env) |*env| env else null,
        .verbose = cli.verbose,
        .stream = cli.stream,
    };

    if (cli.context_window) |n| agent_cfg.compaction.context_window = n;
    var live = coding.live_state.LiveState{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .agent_dir = agent_dir,
        .trust_project = trust_project,
        .thinking = cli.thinking,
        .settings = &settings,
        .requested_context_window = cli.context_window,
        .catalog = catalog,
        .available = available,
        .choices = choices,
        .scoped = scoped,
        .custom = has_custom,
        .agent_cfg = &agent_cfg,
        .snapshot = &snapshot,
        .owned_system = &owned_system,
        .owned_context = &owned_context,
        .model_display = &model,
        .active_model = active_model_field,
        .active_output_limit = output_field,
        .active_input_limits = input_field,
        .requested_input_bytes = cli.max_request_bytes,
        .requested_output_limit = cli.max_output_tokens orelse settings.max_output_tokens,
        .model_display_owned = &model_display_owned,
    };

    if (cli.register_model_alias) |name| {
        const direct = if (openai_storage) |*storage| storage else return error.ModelAliasRequiresCanonicalResponses;
        if (direct.api != .responses or !std.mem.eql(u8, direct.base_url, ai.providers.defaultBaseUrl(.openai)) or
            client.ptr != @as(*anyopaque, @ptrCast(direct)))
            return error.ModelAliasRequiresCanonicalResponses;
        try live.installModelAlias(name, alias_launch_model.?, &direct.model);
    }
    defer live.deinitModelAlias();
    live.applyMetadata(ref.id);
    defer coding.live_state.resetScope(&live);

    // Explicit print-and-export mode
    if (cli.export_path) |ep| {
        if (cli.messages.items.len > 0) {
            // run first then export
            const prompt = try expandInitialPrompt(&live, arena, try joinMessages(arena, cli.messages.items), vendor, initial_template_at_front);
            var result = try agent.runStored(gpa, io, cwd, client, &store, prompt, agent_cfg, null, null);
            defer result.deinit(gpa);
            if (result.hit_turn_limit) {
                try store.save(io);
                return error.TurnLimit;
            }
        }
        // Recheck both the input and the save slot at publication.
        try coding.export_html.writePrintFile(gpa, io, &store, opened_export_input, ep);
        try store.save(io);
        return;
    }

    // Fresh, stateless collected print has no final answer when no input was
    // supplied. An explicit blank token still goes through prompt validation.
    if (fresh_collected_print and cli.messages.items.len == 0 and
        cli.file_args.items.len == 0 and agent_cfg.input_images.len == 0)
    {
        return;
    }

    // Validate the entire sequence before issuing even one model call.
    var prompts: []const []const u8 = if (cli.print or cli.mode == .json)
        try preparePrompts(arena, &live, vendor, cli.messages.items, sequence, max_turns, initial_template_at_front)
    else
        &.{};

    var literal_print_prompt: [1][]const u8 = undefined;
    if (empty_print_file) |file| {
        if (prompts.len == 1) {
            // Keep the old byte budget and validate the entire original prompt.
            // Omit only the known empty label in the exact literal join.
            const prepared = prompts[0];
            if (file.literal) |literal| {
                if (prepared.len == literal.len + 1 + file.label.len and
                    std.mem.startsWith(u8, prepared, literal) and prepared[literal.len] == ' ' and
                    std.mem.eql(u8, prepared[literal.len + 1 ..], file.label))
                {
                    literal_print_prompt = .{literal};
                    prompts = &literal_print_prompt;
                }
            } else if (std.mem.eql(u8, prepared, file.label)) return;
        }
    }

    if (responses_cutoff_cap) |cap| {
        if (prompts.len != 1) return error.ExpectedChatOutputCutoff;
        if (agent_cfg.max_turns == 0) return error.TurnLimit;
        if (openai_storage) |*source| {
            return coding.modes.printFinalCollectedResponsesCutoff(gpa, io, cwd, client, source, &store, prompts[0], &agent_cfg, cap);
        }
        return error.ExpectedChatOutputCutoff;
    }

    if (messages_cutoff_cap) |cap| {
        if (prompts.len != 1) return error.ExpectedChatOutputCutoff;
        if (agent_cfg.max_turns == 0) return error.TurnLimit;
        if (anthropic_storage) |*source| {
            return coding.modes.printFinalCollectedMessagesCutoff(gpa, io, cwd, client, source, &store, prompts[0], &agent_cfg, cap);
        }
        return error.ExpectedChatOutputCutoff;
    }

    if (google_cutoff_cap) |cap| {
        if (prompts.len != 1) return error.ExpectedChatOutputCutoff;
        if (agent_cfg.max_turns == 0) return error.TurnLimit;
        if (google_storage) |*source| {
            return coding.modes.printFinalCollectedGoogleCutoff(gpa, io, cwd, client, source, &store, prompts[0], &agent_cfg, cap);
        }
        return error.ExpectedChatOutputCutoff;
    }

    // RPC control mode and Pi-style print JSON share an event codec.
    if (cli.mode == .rpc or cli.event_format == .pi) {
        var server = coding.rpc.Server{
            .live = &live,
            .store = &store,
            .client = client,
            .provider = vendor,
            .queue = .{ .gpa = gpa, .io = io },
            .concurrent = cli.rpc_async,
            .allow_shell = cli.rpc_shell,
            .state_events = cli.rpc_state_events,
            .settled_events = cli.rpc_settled_events or cli.json_settled_events,
            .queue_events = cli.rpc_queue_events,
            .tool_call_deltas = cli.tool_call_deltas,
            .wire_deltas = cli.pi_wire_deltas,
            .text_lifecycle_events = cli.pi_text_lifecycle_events,
            .output_cutoff = if (cli.report_output_cutoff and cli.event_format == .pi) &output_cutoff else null,
            .retry_attempt_events = cli.pi_retry_attempt_events,
            .all_request_retry_events = cli.pi_all_request_retry_events,
        };
        defer server.deinit();
        if (cli.event_format == .pi) return server.printSequence(arena, prompts);
        server.queue.setMode(.steer, settings.steering_mode);
        server.queue.setMode(.followUp, settings.follow_up_mode);
        try runRpcMode(gpa, io, &server);
        _ = server.cancelManualSummary();
        try server.join();
        return;
    }

    if (prompts.len != 0) {
        // A collected script reports one final answer; its no-tools runs
        // have no verbose tool output to show between prompts.
        const collected_script = cli.prompt_sequence and prompts.len > 1 and cli.mode == .text and !cli.stream;
        const verbose_print = cli.verbose and !collected_script;
        for (prompts, 0..) |prompt, i| {
            if (agent_cfg.max_turns == 0) return error.TurnLimit;
            if (i != 0) agent_cfg.input_images = &.{};
            if (i + 1 == prompts.len and cli.mode == .text and !cli.stream and !cli.verbose and
                !cli.report_output_cutoff and
                ((provider == .openai and (!responses_api or !prefer_native_responses_sse)) or
                    (provider == .ant_ling and native_ant_ling) or
                    (provider == .xai and scoped_responses and responses_api and !prefer_native_responses_sse and
                        cli.print and !cli.prompt_sequence and !cli.offline and
                        std.mem.eql(u8, cli.provider orelse "", "xai") and
                        (cli.no_tools or cli.no_builtin_tools) and cli.tools == null and !cli.rpc_shell)) and
                !has_custom and custom_base == null and cli.models_file == null)
            {
                if (openai_storage) |*source| {
                    return coding.modes.printFinalCollectedChat(gpa, io, cwd, client, source, &store, prompt, &agent_cfg);
                }
            }
            if (i + 1 == prompts.len and cli.mode == .text and !cli.stream and !cli.verbose and
                !cli.report_output_cutoff and provider == .anthropic and !has_custom and
                custom_base == null and cli.models_file == null)
            {
                if (anthropic_storage) |*source| {
                    return coding.modes.printFinalCollectedMessages(gpa, io, cwd, client, source, &store, prompt, &agent_cfg);
                }
            }
            if (i + 1 == prompts.len and cli.mode == .text and !cli.stream and !cli.verbose and
                !cli.report_output_cutoff and provider == .google and !has_custom and
                custom_base == null and cli.models_file == null)
            {
                if (google_storage) |*source| {
                    return coding.modes.printFinalCollectedGoogle(gpa, io, cwd, client, source, &store, prompt, &agent_cfg);
                }
            }
            var json = coding.modes.JsonEmitter{ .io = io };
            var plain = coding.modes.PrintEmitter{ .io = io, .verbose = verbose_print, .stream = cli.stream };
            var result = if (cli.mode == .json)
                try coding.modes.runVisible(gpa, io, cwd, client, &store, prompt, agent_cfg, &json)
            else
                coding.modes.runVisible(gpa, io, cwd, client, &store, prompt, agent_cfg, &plain) catch |err| {
                    if (cli.report_output_cutoff and err == error.OutputTruncated) {
                        const prefix = output_cutoff.collected();
                        // Preserve the actual failure even if this optional
                        // display write fails. Never send text to stderr.
                        if (prefix.len != 0) tui.render.printLine(io, prefix) catch {};
                    }
                    return err;
                };
            defer result.deinit(gpa);
            agent_cfg.max_turns -|= result.turns;
            if (result.hit_turn_limit) return error.TurnLimit;
            if (i + 1 == prompts.len and cli.mode == .text and !cli.stream and !verbose_print)
                try tui.render.printLine(io, result.final_text);
        }
        return;
    }

    // Interactive REPL
    var themes = try tui.theme.Snapshot.init(gpa, io, .{
        .agent_dir = agent_dir,
        .project_dir = if (trust_project) cwd else null,
        .paths = cli.themes.items,
        .disabled = cli.no_themes,
        .package_themes = cli.package_themes,
        .project_package_palette_filters = project_package_palette_filters,
        .rgb_enabled = tui.theme.trueColor(environ, settings.true_color),
        .appearance = tui.theme.terminalAppearance(if (interactive_terminal) environ.get("COLORFGBG") else null),
    });
    defer themes.deinit();
    if (cli.use_theme) |name| {
        try themes.selectExplicitCli(name);
    } else if (settings.theme) |name| {
        // A title can select built-in or explicitly loaded palettes without
        // bringing any disabled discovery back into scope.
        themes.registry.select(name) catch {};
    }
    tui.render.setPalette(themes.registry.get());
    defer tui.render.setPalette(.{});
    var keymap = try keybindings_source.load(gpa, io);
    const exit_screen = "\x1b[?1049l";
    var paste_enabled = false;
    if (interactive_terminal) {
        try tui.render.writeAll(io, tui.input.enable_paste);
        paste_enabled = true;
    }
    defer if (paste_enabled) tui.render.writeAll(io, tui.input.disable_paste) catch {};
    var screen_open = false;
    if (fullscreen) {
        try tui.render.writeAll(io, "\x1b[?1049h\x1b[H");
        screen_open = true;
    }
    defer if (screen_open) tui.render.writeAll(io, exit_screen) catch {};
    var settled_program_state: tui.capabilities.ProgramState = .idle;
    const program_status: tui.capabilities.ProgramStatus = .{
        .io = io,
        .settled = &settled_program_state,
        .enabled = tui.capabilities.ProgramStatus.allowed(
            interactive_terminal,
            environ.get("PI_PROGRAM_STATUS"),
            environ.get("TERM"),
            environ.get("TMUX") != null or environ.get("STY") != null,
        ),
    };
    program_status.report(.idle);
    defer program_status.report(.clear);
    const startup: coding.settings.QuietStartup = if (cli.verbose) .full else settings.quiet_startup;
    switch (startup) {
        .full => try tui.render.renderHeader(io, config.version, snapshot.context_count, snapshot.found.len),
        .header => try tui.render.renderStartupHeaderOnly(io, config.version),
        .quiet => {},
    }
    if (startup != .quiet) try tui.render.printLine(io, "Type a prompt and press Enter. Commands: /help /quit /session /paste");

    var foreground = tui.input.Foreground{ .reader = prompt_reader, .interrupts = &keymap.interrupts };
    if (fullscreen and provider != .mock) {
        agent_cfg.request_monitor = foreground.monitor();
        try tui.render.printLine(io, "Press Ctrl+C first while waiting for a model to cancel that request.");
    }

    const settings_text = try coding.settings.formatSettings(arena, settings);
    var presentation = coding.settings.LocalPresentation.fromStartup(settings);
    const clear_shrinking_frame_env = std.mem.eql(u8, environ.get("PI_CLEAR_ON_SHRINK") orelse "", "1");
    const local_mac_terminal = @import("builtin").os.tag == .macos and
        environ.get("SSH_CONNECTION") == null and environ.get("SSH_CLIENT") == null;
    // Formatting is for the actual REPL terminal, never a redirected stream.
    const code_indent: tui.markdown.CodeIndent = if (interactive_terminal) settings.markdown_code_indent else .{};
    const output_pad = interactive_terminal and settings.output_pad;
    const usage_notices: coding.settings.NoticeSettings = if (interactive_terminal) settings.notices else .{};
    var terminal_links = interactive_terminal and tui.capabilities.links(
        if (settings.terminal_links_explicit) settings.terminal_links else null,
        environ.get("PI_HYPERLINKS"),
    );
    const startup_terminal_links = terminal_links;
    const hardware_cursor_override = environ.get("PI_HARDWARE_CURSOR");
    const terminal_clipboard = tui.clipboard.allowed(
        fullscreen,
        environ.get("PI_CLIPBOARD_OSC52"),
        environ.get("TERM"),
        environ.get("SSH_CONNECTION") != null or environ.get("SSH_CLIENT") != null or
            environ.get("SSH_TTY") != null or environ.get("TMUX") != null or environ.get("STY") != null,
    );

    const local_fullscreen_terminal = fullscreen and environ.get("SSH_CONNECTION") == null and
        environ.get("SSH_CLIENT") == null and environ.get("SSH_TTY") == null and
        environ.get("TMUX") == null and environ.get("STY") == null;
    const owner_palette_auto_rgb: ?bool = if (coding.settings.LocalPresentation.ownerPaletteReloadAllowed(
        &settings,
        color_output_enabled,
        local_fullscreen_terminal,
        agent_dir != null,
    ))
        (if (settings.true_color == null) themes.options.rgb_enabled else tui.theme.trueColor(environ, null))
    else
        null;
    const clipboard_image_consent = tui.clipboard.imagePasteAllowed(local_fullscreen_terminal, environ.get("PI_CLIPBOARD_IMAGE"), environ.get("TERM"), false);
    if (cli.messages.items.len > 0) {
        const prompt = try expandInitialPrompt(&live, arena, try joinMessages(arena, cli.messages.items), vendor, initial_template_at_front);
        const startup_assistant_pad = presentation.collectedAssistantOutputPad(&settings, local_fullscreen_terminal and screen_open and paste_enabled and !agent_cfg.stream and !agent_cfg.verbose, output_pad);
        try runOne(gpa, io, cwd, client, &store, prompt, agent_cfg, agent_cfg.verbose, fullscreen and settings.terminal_progress, code_indent, startup_assistant_pad, terminal_links, interactive_terminal and presentation.mermaid == .final, interactive_terminal and presentation.mermaid == .streaming, program_status, usage_notices);
        agent_cfg.input_images = &.{};
        try store.save(io);
    }

    var next_draft: ?[]u8 = null;
    defer if (next_draft) |draft| gpa.free(draft);
    var chooser_draft: tui.editor.OwnedChooser = .{};
    defer chooser_draft.discard(gpa);
    var chooser_owner: ?ComposerChooserOwner = null;
    defer clearChooserOwner(gpa, &chooser_owner);
    var follow_up_drafts: coding.followup_drafts.Queue = .{};
    defer follow_up_drafts.deinit(gpa);
    var follow_up_review_pending = false;
    var attachment: coding.local_attachment.Pending = .{};
    defer attachment.clear(gpa);
    var history: tui.editor.History = .{};
    defer history.clear(gpa);
    var command_names: [coding.resources.builtins.len + coding.resources.max_commands][]const u8 = undefined;
    const reserved = &coding.resources.builtins;
    @memcpy(command_names[0..reserved.len], reserved);
    while (true) {
        var visible_commands: usize = reserved.len;
        for (snapshot.commands) |cmd| {
            if (!settings.enable_skill_commands and std.mem.eql(u8, cmd.source, "skill")) continue;
            command_names[visible_commands] = cmd.name;
            visible_commands += 1;
        }
        if (fullscreen) {
            try tui.render.status(io, vendor, model orelse "", sess.entries.items.len);
            const active = try agent_cfg.contextUsage(gpa, sess);
            try tui.render.sessionUsage(io, active, sess.usageTotals());
        }
        if (follow_up_drafts.sync(gpa, sess.id, sess.tip_id))
            try tui.render.printLine(io, "Held follow-up drafts cleared because the active conversation changed.");
        const attachment_context: coding.local_attachment.Conversation = .{ .id = sess.id, .tip = sess.tip_id };
        if (attachment.sync(gpa, attachment_context))
            try tui.render.printLine(io, "Staged PNG cleared because the active conversation changed.");
        const draft = next_draft;
        next_draft = null;
        defer if (draft) |text| gpa.free(text);
        const autocomplete_limit = presentation.autocompleteLimit(&settings, local_fullscreen_terminal);
        const hardware_cursor = tui.capabilities.hardwareCursor(
            presentation.composerHardwareCursor(&settings, local_fullscreen_terminal and screen_open and paste_enabled),
            hardware_cursor_override,
        );
        const queued_review = if (follow_up_review_pending and draft == null)
            follow_up_drafts.latestForReview(sess.id, sess.tip_id)
        else
            null;
        follow_up_review_pending = false;
        var queued_review_entered = false;
        const initial_literal: ?[]const u8 = if (queued_review) |text| text else draft;
        const escape_timeout_setting = environ.get("PI_TUI_ESC_TIMEOUT");
        const escape_timeout = tui.input.escapeTimeout(escape_timeout_setting);
        const posix = @import("builtin").os.tag == .linux or @import("builtin").os.tag == .macos;
        const owned_chooser = local_fullscreen_terminal and screen_open and paste_enabled;
        const double_escape_action = presentation.composerDoubleEscape(owned_chooser);
        const can_park = posix and owned_chooser and
            initial_literal == null and escape_timeout != null and
            coding.pickers.hasOwnedChooserTarget(sess, double_escape_action);
        if (chooser_draft.willRestore()) {
            const same_owner = if (chooser_owner) |*owner| owner.matches(&store) else false;
            if (!can_park or !same_owner) {
                chooser_draft.discard(gpa);
                clearChooserOwner(gpa, &chooser_owner);
            }
        }
        // An allocation refusal disables only this optional handoff, before
        // any draft is parked or the chooser is allowed to read.
        if (can_park and chooser_owner == null) {
            if (ComposerChooserOwner.capture(gpa, &store)) |owner| {
                chooser_owner = owner;
            } else |_| {}
        }
        const composer_read_outcome = tui.input.readWithOwnedChooser(prompt_reader, gpa, io, fullscreen, &history, command_names[0..visible_commands], keymap, initial_literal, .{ .autocomplete_max_visible = autocomplete_limit, .seeded_literal_entered = if (queued_review != null) &queued_review_entered else null, .editor_padding_x = presentation.composerPadding(&settings, local_fullscreen_terminal and screen_open and paste_enabled), .double_escape = double_escape_action, .software_caret = !hardware_cursor, .clear_on_shrink = fullscreen and (presentation.clear_on_shrink orelse clear_shrinking_frame_env), .escape_timeout_ms = escape_timeout, .draft_clipboard = terminal_clipboard, .draft_copy_on_select = settings.draft_copy_on_select, .external_editor = if (settings.external_editor) |program| (if (agent_dir) |profile| .{ .program = program, .profile = profile, .environment = environ } else null) else null, .fullscreen_ownership = if (screen_open and paste_enabled) .{ .screen = &screen_open, .paste = &paste_enabled, .idle_resize = local_fullscreen_terminal } else null }, if (can_park and chooser_owner != null) &chooser_draft else null) catch |err| {
            chooser_draft.discard(gpa);
            clearChooserOwner(gpa, &chooser_owner);
            switch (err) {
                error.EndOfStream => break,
                error.CredentialsInPaste => {
                    try tui.render.printLine(io, "Paste discarded: do not paste login commands into the chat.");
                    continue;
                },
                else => return err,
            }
        };
        // Only collected presentation in the current direct fullscreen
        // session sees the committed owner setting and admitted project override.
        const local_collected_output = local_fullscreen_terminal and !agent_cfg.stream;
        const turn_output_pad = if (local_collected_output)
            settings.project_output_pad orelse (presentation.output_pad orelse false)
        else
            output_pad;
        const slash_ctx = coding.slash.SlashContext{
            .gpa = gpa,
            .io = io,
            .cwd = cwd,
            .sess = sess,
            .store = &store,
            .session_dir = session_dir,
            .agent_dir = agent_dir,
            .model = &model,
            .provider = &provider_name,
            .settings_text = settings_text,
            .trust_project = trust_project,
            .live = &live,
            .themes = &themes,
            .local_presentation = if (local_fullscreen_terminal) &presentation else null,
            .owner_palette_auto_rgb = owner_palette_auto_rgb,
            .pad_collected_reports = local_collected_output and turn_output_pad,
            .mcp_disabled = cli.no_mcp,
            .bindings = &keymap,
            .transcript_scrollbar = presentation.transcriptScrollbar(
                &settings,
                local_fullscreen_terminal and screen_open and paste_enabled and agent_dir != null,
            ),
            .transcript_wheel = presentation.transcriptWheel(settings.transcript_wheel, local_fullscreen_terminal and screen_open and paste_enabled and agent_dir != null),
            .transcript_wheel_accelerate = !local_mac_terminal,
            .collapse_changelog = presentation.collapseChangelog(
                settings.collapse_changelog,
                local_fullscreen_terminal and screen_open and paste_enabled and !trust_project,
            ),
            .terminal_clipboard = terminal_clipboard,
            .local_fullscreen = local_fullscreen_terminal,
            .local_transcript_viewport = local_fullscreen_terminal and screen_open and paste_enabled,
            .owned_tree_escape_timeout_ms = if (owned_chooser and (posix or @import("builtin").os.tag == .windows))
                (if (escape_timeout_setting == null) 10 else escape_timeout)
            else
                null,
            .local_compaction_notice = usage_notices.compaction_costs,
            .program_status = if (local_fullscreen_terminal) program_status else null,
            .keybindings_source = keybindings_source,
        };

        if (composer_read_outcome == .chooser) {
            const owner = if (chooser_owner) |*current| current else return error.InvalidInput;
            if (!can_park or !owner.matches(&store)) {
                chooser_draft.discard(gpa);
                clearChooserOwner(gpa, &chooser_owner);
                continue;
            }
            const outcome = coding.pickers.dispatchOwnedChooser(slash_ctx, prompt_reader, composer_read_outcome.chooser) catch |err| {
                chooser_draft.discard(gpa);
                clearChooserOwner(gpa, &chooser_owner);
                switch (err) {
                    error.EndOfStream => break,
                    error.InvalidPaste, error.InvalidInput, error.UnterminatedPaste, error.LineTooLong, error.TerminalRestoreFailed, error.ReadFailed, error.WriteFailed => return err,
                    else => {
                        try tui.render.printLine(io, @errorName(err));
                        continue;
                    },
                }
            };
            switch (outcome) {
                .cancelled => {
                    if (owner.matches(&store) and chooser_draft.restoreAfterCancel()) continue;
                    chooser_draft.discard(gpa);
                    clearChooserOwner(gpa, &chooser_owner);
                    continue;
                },
                .normal => |result| {
                    chooser_draft.discard(gpa);
                    clearChooserOwner(gpa, &chooser_owner);
                    switch (result) {
                        .skip, .handled => continue,
                        .switched => |prefill| {
                            next_draft = prefill;
                            history.clear(gpa);
                            try store.save(io);
                            continue;
                        },
                    }
                },
            }
        }
        chooser_draft.discard(gpa);
        clearChooserOwner(gpa, &chooser_owner);
        const input = composer_read_outcome.message;
        var owned_input_text: ?[]u8 = input.text;
        defer if (owned_input_text) |text| gpa.free(text);
        switch (input.intent) {
            .submit => {
                if (queued_review_entered) {
                    const reviewed = queued_review orelse continue;
                    const taken = follow_up_drafts.takeReviewedLatest(gpa, sess.id, sess.tip_id, reviewed) orelse continue;
                    gpa.free(taken);
                }
            },
            .hold_follow_up => {
                follow_up_drafts.stage(gpa, input.text, sess.id, sess.tip_id) catch |err| switch (err) {
                    error.FollowUpDraftQueueFull, error.InvalidFollowUpDraft, error.FollowUpDraftContextChanged => {
                        retainRefusedFollowUpDraft(&next_draft, &owned_input_text);
                        try tui.render.printLine(io, "Follow-up draft was not queued; it is back in the editor for review.");
                        continue;
                    },
                    else => return err,
                };
                try tui.render.printLine(io, "Follow-up draft held locally; not sent.");
                continue;
            },
            .stage_clipboard_image => {
                if (input.text.len != 0) next_draft = try gpa.dupe(u8, input.text);
                if (!clipboard_image_consent) {
                    try tui.render.printLine(io, "Clipboard image capture is off; the draft was kept.");
                    continue;
                }
                const blocked = agent_cfg.block_images or agent_cfg.model_blocks_images or settings.block_images;
                if (blocked) {
                    try tui.render.printLine(io, "Images are blocked for this model or profile; the draft was kept.");
                    continue;
                }
                const captured = tui.clipboard.captureLocalPng(gpa, clipboard_image_consent) catch |err| {
                    try tui.render.printLine(io, @errorName(err));
                    continue;
                } orelse {
                    try tui.render.printLine(io, "No supported PNG was available on the clipboard.");
                    continue;
                };
                defer {
                    std.crypto.secureZero(u8, captured);
                    gpa.free(captured);
                }
                attachment.stageCaptured(gpa, captured, attachment_context, blocked, settings.resize_explicit_png) catch |err| {
                    try tui.render.printLine(io, @errorName(err));
                    continue;
                };
                try tui.render.printLine(io, "Clipboard PNG staged locally. Use /attach send <prompt> to submit it once.");
                continue;
            },
            .restore_follow_up => {
                follow_up_review_pending = follow_up_drafts.len() != 0;
                try tui.render.printLine(io, if (follow_up_review_pending)
                    "Recovered follow-up draft for review."
                else
                    "No follow-up draft is queued.");
                continue;
            },
        }
        const trimmed = std.mem.trim(u8, input.text, " \t\r\n");
        if (trimmed.len == 0) continue;
        const command_end = std.mem.indexOfAny(u8, trimmed, " \t") orelse trimmed.len;
        const turn_assistant_pad = presentation.collectedAssistantOutputPad(&settings, local_collected_output and !agent_cfg.verbose, turn_output_pad);
        // Local non-verbose turns share the committed owner indent.
        const turn_code_indent = if (local_fullscreen_terminal and !agent_cfg.verbose)
            presentation.codeBlockIndent(settings.project_markdown_code_indent)
        else
            code_indent;
        const turn_progress = presentation.laterTurnProgress(
            fullscreen and settings.terminal_progress,
            local_fullscreen_terminal and screen_open and paste_enabled and !trust_project,
        );
        terminal_links = presentation.laterTurnLinks(
            startup_terminal_links,
            local_fullscreen_terminal and screen_open and paste_enabled and agent_dir != null and !agent_cfg.stream and !agent_cfg.verbose,
        );
        if (!input.literal and std.mem.eql(u8, trimmed[0..command_end], "/attach")) {
            if (!local_fullscreen_terminal) {
                try tui.render.printLine(io, "Attachments require a direct local fullscreen terminal.");
                continue;
            }
            const arg = std.mem.trim(u8, trimmed[command_end..], " \t");
            const action_end = std.mem.indexOfAny(u8, arg, " \t") orelse arg.len;
            const action = arg[0..action_end];
            const value = std.mem.trim(u8, arg[action_end..], " \t");
            const blocked = agent_cfg.block_images or agent_cfg.model_blocks_images or settings.block_images;
            if (std.mem.eql(u8, action, "clear") and value.len == 0) {
                attachment.clear(gpa);
                try tui.render.printLine(io, "No PNG is staged.");
            } else if (std.mem.eql(u8, action, "add") and value.len != 0) {
                attachment.stage(gpa, io, Io.Dir.cwd(), value, attachment_context, blocked, settings.resize_explicit_png) catch |err| {
                    try tui.render.printLine(io, @errorName(err));
                    continue;
                };
                try tui.render.printLine(io, "PNG staged locally. Use /attach send <prompt> to submit it once, or /attach clear.");
            } else if (std.mem.eql(u8, action, "send") and value.len != 0) {
                if (blocked) {
                    attachment.clear(gpa);
                    try tui.render.printLine(io, "Images are blocked for this model or profile. Nothing was sent.");
                    continue;
                }
                if (!attachment.hasImage()) {
                    try tui.render.printLine(io, "No PNG is staged.");
                    continue;
                }
                // This is literal user text, not a slash/template expansion,
                // and the media is neither stored nor reused by later turns.
                defer attachment.clear(gpa);
                var with_attachment = agent_cfg;
                with_attachment.input_images = attachment.view();
                try runOne(gpa, io, cwd, client, &store, value, with_attachment, agent_cfg.verbose, turn_progress, turn_code_indent, turn_assistant_pad, terminal_links, interactive_terminal and presentation.mermaid == .final, interactive_terminal and presentation.mermaid == .streaming, program_status, usage_notices);
                try store.save(io);
            } else {
                try tui.render.printLine(io, if (attachment.hasImage()) "One PNG is staged." else "No PNG is staged.");
                try tui.render.printLine(io, "Use /attach add <PNG filename>, /attach send <prompt>, or /attach clear.");
            }
            continue;
        }

        if (!input.literal and std.mem.eql(u8, trimmed[0..command_end], "/follow-up")) {
            if (fullscreen and std.mem.eql(u8, std.mem.trim(u8, trimmed[command_end..], " \t"), "send")) {
                if (follow_up_drafts.take(gpa, false)) |held| {
                    defer gpa.free(held);
                    // The held text is data; never reparse a slash command
                    // or automatically replay an attempted provider message.
                    try runOne(gpa, io, cwd, client, &store, held, agent_cfg, agent_cfg.verbose, turn_progress, turn_code_indent, turn_assistant_pad, terminal_links, interactive_terminal and presentation.mermaid == .final, interactive_terminal and presentation.mermaid == .streaming, program_status, usage_notices);
                    try store.save(io);
                    try follow_up_drafts.afterDispatch(gpa, sess.id, sess.tip_id);
                } else try tui.render.printLine(io, "No follow-up draft is queued.");
            } else if (fullscreen and command_end == trimmed.len) {
                var label: [112]u8 = undefined;
                try tui.render.printLine(io, try std.fmt.bufPrint(&label, "{d} follow-up drafts held; use /follow-up send to send the oldest.", .{follow_up_drafts.len()}));
            } else try tui.render.printLine(io, "Use /follow-up send in fullscreen to send one held draft.");
            continue;
        }

        if (!input.literal and std.mem.eql(u8, trimmed, "/debug")) {
            try tui.render.printLine(io, "Debug is unavailable. Nothing was sent.");
            continue;
        }

        const expanded = if (input.literal) null else snapshot.expand(gpa, trimmed, model orelse "", vendor) catch |err| {
            try tui.render.printLine(io, @errorName(err));
            continue;
        };
        defer if (expanded) |msg| gpa.free(msg);
        if (!input.literal and expanded == null and trimmed[0] == '/') {
            if (try coding.slash.handleReadOnly(slash_ctx, trimmed)) continue;
            const resume_picker = std.mem.eql(u8, trimmed, "/resume");
            const resume_direct = std.mem.startsWith(u8, trimmed, "/resume ");
            const fork_picker = std.mem.eql(u8, trimmed, "/fork");
            // Pi waits 10ms for lone Escape only when the existing override
            // is absent. Do not reinterpret an empty or malformed override.
            const fork_escape_timeout: ?u16 = if (escape_timeout_setting == null) 10 else escape_timeout;
            const clone_direct = std.mem.eql(u8, trimmed, "/clone") or std.mem.startsWith(u8, trimmed, "/clone ");
            var status_derived_id_buffer: [128]u8 = undefined;
            const status_derived_previous: ?[]const u8 = identity: {
                if ((!fork_picker and !clone_direct) or !local_fullscreen_terminal or !screen_open or !paste_enabled or !program_status.enabled or sess.foreign_source or store.path == null)
                    break :identity null;
                agent.session.validateSessionId(sess.id) catch break :identity null;
                @memcpy(status_derived_id_buffer[0..sess.id.len], sess.id);
                break :identity status_derived_id_buffer[0..sess.id.len];
            };
            var native_resume_origin = false;
            var status_resume_id_buffer: [128]u8 = undefined;
            const status_resume_previous: ?[]const u8 = identity: {
                if ((!resume_picker and !resume_direct) or !local_fullscreen_terminal or !screen_open or !paste_enabled or !program_status.enabled or sess.foreign_source)
                    break :identity null;
                agent.session.validateSessionId(sess.id) catch break :identity null;
                @memcpy(status_resume_id_buffer[0..sess.id.len], sess.id);
                break :identity status_resume_id_buffer[0..sess.id.len];
            };
            const ResumeStatus = struct {
                fn report(status: tui.capabilities.ProgramStatus, before_id: ?[]const u8, selected_session: *const agent.session.Session) void {
                    const old_id = before_id orelse return;
                    if (selected_session.foreign_source) return;
                    agent.session.validateSessionId(selected_session.id) catch return;
                    if (!std.mem.eql(u8, old_id, selected_session.id)) status.report(.idle);
                }
            };
            if (fullscreen) {
                const picker_result = if (resume_picker and status_resume_previous != null)
                    coding.pickers.dispatchWithNativeResumeOrigin(slash_ctx, prompt_reader, trimmed, &native_resume_origin)
                else if (fork_picker and (posix or @import("builtin").os.tag == .windows) and slash_ctx.local_transcript_viewport and fork_escape_timeout != null)
                    coding.pickers.dispatchOwnedForkWithEscapeTimeout(slash_ctx, prompt_reader, fork_escape_timeout.?)
                else
                    coding.pickers.dispatch(slash_ctx, prompt_reader, trimmed);
                const result = picker_result catch |err| switch (err) {
                    // Do not interpret trailing bytes of a malformed or oversized
                    // paste as commands after returning from a selector.
                    error.EndOfStream => break,
                    error.InvalidPaste, error.InvalidInput, error.UnterminatedPaste, error.LineTooLong, error.TerminalRestoreFailed, error.ReadFailed, error.WriteFailed => return err,
                    else => {
                        try tui.render.printLine(io, @errorName(err));
                        continue;
                    },
                };
                switch (result) {
                    .skip => {},
                    .handled => continue,
                    .switched => |prefill| {
                        next_draft = prefill;
                        history.clear(gpa);
                        try store.save(io);
                        if (native_resume_origin) ResumeStatus.report(program_status, status_resume_previous, sess);
                        if (fork_picker and prefill != null and store.exists and store.path != null and !sess.dirty)
                            ResumeStatus.report(program_status, status_derived_previous, sess);
                        continue;
                    },
                }
            }
            // The native setter uses a literal ASCII space after /name.
            // Bare /name and any template/other command have already kept
            // their ordinary routing; do not send a rejected title as a prompt.
            if (input.unconfirmed_plain_submission and std.mem.startsWith(u8, trimmed, "/name ")) {
                try tui.render.printLine(io, "Session name not changed: submit /name on a complete line without embedded carriage returns.");
                continue;
            }
            var status_new_id_buffer: [128]u8 = undefined;
            const status_new_previous: ?[]const u8 = identity: {
                if (!local_fullscreen_terminal or !screen_open or !paste_enabled or !program_status.enabled or sess.foreign_source or !std.mem.eql(u8, trimmed, "/new"))
                    break :identity null;
                agent.session.validateSessionId(sess.id) catch break :identity null;
                @memcpy(status_new_id_buffer[0..sess.id.len], sess.id);
                break :identity status_new_id_buffer[0..sess.id.len];
            };
            const slash_result = if (resume_direct and status_resume_previous != null)
                coding.slash.handleWithNativeResumeOrigin(slash_ctx, trimmed, &native_resume_origin)
            else
                coding.slash.handle(slash_ctx, trimmed);
            const sr = slash_result catch |err| {
                try tui.render.printLine(io, @errorName(err));
                continue;
            };
            switch (sr) {
                .quit => break,
                .handled, .navigated => {
                    try store.save(io);
                    if (sr == .navigated and native_resume_origin) ResumeStatus.report(program_status, status_resume_previous, sess);
                    if (sr == .navigated and clone_direct and store.exists and store.path != null and !sess.dirty)
                        ResumeStatus.report(program_status, status_derived_previous, sess);
                    if (sr == .navigated) {
                        if (status_new_previous) |prior_id| {
                            if (!sess.foreign_source) {
                                if (agent.session.validateSessionId(sess.id)) |_| {
                                    if (!std.mem.eql(u8, prior_id, sess.id)) program_status.report(.idle);
                                } else |_| {}
                            }
                        }
                    }
                    // Recall belongs to this active session/branch. Keep it
                    // on failed navigation rather than guessing from command text.
                    if (fullscreen and sr == .navigated) history.clear(gpa);
                    continue;
                },
                .not_command, .run_prompt => {},
            }
        }

        // agent_cfg is var; by-value copy picks up /reload and /model side effects on prompts.
        try runOne(gpa, io, cwd, client, &store, if (input.literal) input.text else expanded orelse trimmed, agent_cfg, agent_cfg.verbose, turn_progress, turn_code_indent, turn_assistant_pad, terminal_links, interactive_terminal and presentation.mermaid == .final, interactive_terminal and presentation.mermaid == .streaming, program_status, usage_notices);
        try store.save(io);
    }

    try store.save(io);
    const exit_output = presentation.exitOutput(
        settings.fullscreen_exit_output,
        screen_open and local_fullscreen_terminal and !trust_project,
    );
    if (screen_open and exit_output != .unchanged) {
        try tui.render.writeAll(io, exit_screen);
        screen_open = false;
        if (paste_enabled) {
            try tui.render.writeAll(io, tui.input.disable_paste);
            paste_enabled = false;
        }
        switch (exit_output) {
            .unchanged => unreachable,
            .transcript => try tui.render.exitTranscript(io, gpa, sess),
            .@"resume-hint" => if (store.exists and store.path != null) try tui.render.exitResumeHint(io, sess.id),
        }
    }
}

fn runOne(
    gpa: std.mem.Allocator,
    io: Io,
    cwd: []const u8,
    client: ai.ModelClient,
    store: *agent.session.Store,
    prompt: []const u8,
    agent_cfg: agent.AgentConfig,
    verbose: bool,
    progress_enabled: bool,
    code_indent: tui.markdown.CodeIndent,
    output_pad: bool,
    terminal_links: bool,
    terminal_diagrams: bool,
    stream_diagrams: bool,
    program_status: tui.capabilities.ProgramStatus,
    usage_notices: coding.settings.NoticeSettings,
) !void {
    if (tui.input.containsLogin(prompt)) {
        try tui.render.printLine(io, "Local login command discarded from prompt.");
        return;
    }
    var diagram_stream: tui.markdown.mermaid.Stream = .{};
    var code_stream: coding.modes.PrintEmitter.CodeStream = .{};
    var emitter = coding.modes.PrintEmitter{
        .io = io,
        .verbose = verbose,
        .stream = agent_cfg.stream,
        .markdown_code_indent = code_indent,
        .output_pad = output_pad,
        .diagrams = if (stream_diagrams and agent_cfg.stream) &diagram_stream else null,
        .code_stream = if (agent_cfg.stream and !verbose and code_indent.text().len != 0) &code_stream else null,
        .notice_settings = usage_notices,
        .notice_session = &store.session,
    };
    program_status.report(.working);
    var final_state: tui.capabilities.ProgramState = .failed;
    defer program_status.report(final_state);
    var progress = tui.render.TurnProgress.begin(io, progress_enabled);
    defer progress.finish();
    const outcome = coding.modes.runVisible(gpa, io, cwd, client, store, prompt, agent_cfg, &emitter);
    progress.finish();
    if (outcome) |_| {} else |err| {
        if (err == error.Aborted or err == error.RetryCancelled) final_state = .idle;
        try emitter.finishPresentation(false);
    }
    var result = outcome catch |err| switch (err) {
        error.Aborted, error.RetryCancelled => {
            final_state = .idle;
            if (emitter.has_text) try tui.render.writeAll(io, "\n");
            try tui.render.printLine(io, "Model request cancelled.");
            return;
        },
        // A single bad provider response should not close the REPL. Local
        // persistence, fixture contract, resource and program errors stay fatal.
        error.ProviderNotFound, error.ProviderRateLimited, error.ProviderRequestFailed, error.ProviderRetryAfter, error.ProviderStopped, error.ProviderStreamError, error.ProviderUnexpectedToolCall, error.ProviderHttpHeaderIdleTimeout, error.ProviderHttpBodyIdleTimeout, error.ProviderTimeout, error.ProviderUnauthorized, error.ProviderUnavailable, error.IncompleteStream, error.OutputTruncated, error.InvalidStream, error.EmptyResponse, error.ResponseTooLarge, error.StreamTooLong, error.TooManyStreamEvents, error.TooManyToolCalls, error.ImageLimitExceeded, error.PromptTooLarge => {
            if (emitter.has_text) try tui.render.writeAll(io, "\n");
            try tui.render.writeAll(io, "Turn failed: ");
            try tui.render.printLine(io, @errorName(err));
            return;
        },
        else => return err,
    };
    defer result.deinit(gpa);
    if (!result.hit_turn_limit) final_state = .done;
    try emitter.finishPresentation(true);
    if (result.hit_turn_limit) {
        try tui.render.printLine(io, "Turn limit reached without a final answer.");
        return;
    }
    if (!agent_cfg.stream and !verbose) try tui.render.renderAssistantWithDiagrams(io, result.final_text, code_indent, output_pad, terminal_links, terminal_diagrams);
}

fn runRpcMode(gpa: std.mem.Allocator, io: Io, server: *coding.rpc.Server) !void {
    var stdin_buf: [8192]u8 = undefined;
    var stdin_reader: Io.File.Reader = .init(.stdin(), io, &stdin_buf);

    while (true) {
        const line = readLine(&stdin_reader, gpa) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        defer gpa.free(line);
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) continue;

        if (!try server.line(trimmed)) break;
    }
}

fn packageUsageError(cmd: []const u8, err: anyerror) anyerror {
    if (coding.packages.commandUsage(cmd)) |help| std.debug.print("Usage: {s}\n", .{help.usage});
    return err;
}

fn runPackageCommand(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    arena: std.mem.Allocator,
    cmd: []const u8,
    cmd_args: []const []const u8,
    allow_direct_local: bool,
) !void {
    if (std.mem.eql(u8, cmd, "config")) {
        const choice = coding.packages.configOptions(cmd_args) catch |err| return packageUsageError(cmd, err);
        const cwd = try std.process.currentPathAlloc(io, arena);
        const registry = if (choice.local) try std.fs.path.join(arena, &.{ cwd, ".pi" }) else try config.agentDir(arena, environ);
        if (choice.inspect) |name| {
            const files = try coding.packages.listResourceFilesInCategory(arena, io, registry, name, choice.inspect_category);
            if (files.len == 0) return tui.render.printLine(io, "(no declared selectable files in enabled categories)");
            for (files) |item| {
                try tui.render.printLine(io, try std.fmt.allocPrint(arena, "{s}\t{s}\t{s}", .{
                    @tagName(item.category), item.path, if (item.enabled) "enabled" else "disabled",
                }));
            }
            return;
        }
        if (choice.change) |change| {
            const changed = try coding.packages.setCategory(gpa, io, registry, change);
            const state = if (change.enabled) "enabled" else "disabled";
            const result = if (changed) state else if (change.enabled) "already enabled" else "already disabled";
            if (change.resource) |path|
                return tui.render.printLine(io, try std.fmt.allocPrint(arena, "{s}: {s} {s} {s}", .{ change.name, @tagName(change.category), path, result }));
            return tui.render.printLine(io, try std.fmt.allocPrint(arena, "{s}: {s} {s}", .{ change.name, @tagName(change.category), result }));
        }
        const registered = try coding.packages.list(gpa, io, registry);
        defer {
            for (registered) |*entry| entry.deinit(gpa);
            gpa.free(registered);
        }
        if (registered.len == 0) return tui.render.printLine(io, "(no packages)");
        for (registered) |entry| {
            try tui.render.printLine(io, try std.fmt.allocPrint(arena, "{s}\tskills={s}\tprompts={s}", .{
                entry.name,
                if (entry.loads(.skills)) "enabled" else "disabled",
                if (entry.loads(.prompts)) "enabled" else "disabled",
            }));
        }
        return;
    }
    var local = false;
    var source: ?[]const u8 = null;
    for (cmd_args) |arg| {
        if (std.mem.eql(u8, arg, "--local") or std.mem.eql(u8, arg, "-l")) {
            local = true;
        } else {
            if (source != null or std.mem.startsWith(u8, arg, "-")) return packageUsageError(cmd, error.InvalidPackageArguments);
            source = arg;
        }
    }
    if (source == null) {
        if (std.mem.eql(u8, cmd, "install")) return packageUsageError(cmd, error.MissingPackagePath);
        if (std.mem.eql(u8, cmd, "remove") or std.mem.eql(u8, cmd, "uninstall"))
            return packageUsageError(cmd, error.MissingPackageName);
    } else if (std.mem.eql(u8, cmd, "list")) return packageUsageError(cmd, error.InvalidPackageArguments);

    const cwd = try std.process.currentPathAlloc(io, arena);
    const agent_dir = if (local) try std.fs.path.join(arena, &.{ cwd, ".pi" }) else try config.agentDir(arena, environ);
    if (std.mem.eql(u8, cmd, "update")) {
        const count = if (source) |selector|
            try coding.packages.verifyFromCwd(gpa, io, agent_dir, cwd, selector)
        else
            try coding.packages.verify(gpa, io, agent_dir, null);
        try tui.render.printLine(io, try std.fmt.allocPrint(arena, "Validated {d} local package(s). Their files are loaded directly; no downloads.", .{count}));
        return;
    }
    if (std.mem.eql(u8, cmd, "install")) {
        var installed = try coding.packages.install(gpa, io, agent_dir, source.?, cwd);
        defer installed.deinit(gpa);
        const msg = try std.fmt.allocPrint(arena, "Installed package {s} -> {s}", .{ installed.name, installed.path });
        try tui.render.printLine(io, msg);
    } else if (std.mem.eql(u8, cmd, "list")) {
        const packages = try coding.packages.list(gpa, io, agent_dir);
        defer {
            for (packages) |*p| {
                var mut = p.*;
                mut.deinit(gpa);
            }
            gpa.free(packages);
        }
        if (packages.len == 0) {
            try tui.render.printLine(io, "(no packages)");
        } else {
            for (packages) |p| {
                const msg = try std.fmt.allocPrint(arena, "{s}\t{s}", .{ p.name, p.path });
                try tui.render.printLine(io, msg);
            }
        }
    } else if (std.mem.eql(u8, cmd, "remove") or std.mem.eql(u8, cmd, "uninstall")) {
        const selector = source.?;
        const removed = if (allow_direct_local and (std.mem.startsWith(u8, selector, "./") or std.mem.indexOfScalar(u8, selector, '/') != null))
            try coding.packages.removeFromCwd(gpa, io, agent_dir, cwd, selector)
        else
            try coding.packages.remove(gpa, io, agent_dir, selector);
        if (removed) {
            try tui.render.printLine(io, "Removed.");
        } else {
            return error.PackageNotFound;
        }
    }
}

fn printSessions(gpa: std.mem.Allocator, io: Io, sessions: []const agent.session.SessionInfo, json: bool) !void {
    if (sessions.len == 0 and !json) try tui.render.printLine(io, "(no sessions)");
    for (sessions, 1..) |entry, index| {
        if (json) {
            const line = try std.json.Stringify.valueAlloc(gpa, entry.display(), .{ .emit_null_optional_fields = false });
            defer gpa.free(line);
            try tui.render.writeAll(io, line);
            try tui.render.writeAll(io, "\n");
        } else {
            const line = try std.fmt.allocPrint(gpa, "{d}. {s}  {s}  {s}", .{ index, entry.id, entry.name, entry.path });
            defer gpa.free(line);
            try tui.render.printLine(io, line);
            if (entry.message_count) |count| {
                const details = try std.fmt.allocPrint(gpa, "   {d} messages{s}{s}", .{
                    count, if (entry.first_message != null) ": " else "", entry.first_message orelse "",
                });
                defer gpa.free(details);
                try tui.render.printLine(io, details);
            }
            if (entry.match) |hit| {
                const details = if (hit.row) |row|
                    try std.fmt.allocPrint(gpa, "   match: {s}, transcript row {d}{s}{s}, byte {d}", .{
                        @tagName(hit.source), row, if (hit.entryId == null) "" else ", entry ", hit.entryId orelse "", hit.offsetBytes,
                    })
                else
                    try std.fmt.allocPrint(gpa, "   match: {s}, byte {d}", .{ @tagName(hit.source), hit.offsetBytes });
                defer gpa.free(details);
                try tui.render.printLine(io, details);
            }
        }
    }
}

const launch_title_max_bytes = 256;

fn normalizeLaunchName(raw: []const u8, storage: *[launch_title_max_bytes]u8) ![]const u8 {
    const view = std.unicode.Utf8View.init(raw) catch return error.InvalidSessionName;
    var it = view.iterator();
    var first: ?usize = null;
    var last: usize = 0;
    var offset: usize = 0;
    // Match Pi's ECMAScript trim before collapsing interior CR/LF runs.
    while (it.nextCodepointSlice()) |part| {
        const scalar_start = offset;
        offset += part.len;
        switch (std.unicode.utf8Decode(part) catch return error.InvalidSessionName) {
            0x09...0x0d, 0x20, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => {},
            else => {
                if (first == null) first = scalar_start;
                last = offset;
            },
        }
    }
    const title_start = first orelse return error.InvalidSessionName;
    const trimmed = raw[title_start..last];
    if (std.mem.indexOfAny(u8, trimmed, "\r\n") == null) {
        if (!agent.session.validLabel(trimmed)) return error.InvalidSessionName;
        return trimmed;
    }

    var len: usize = 0;
    var in_break = false;
    for (trimmed) |byte| {
        const line_break = byte == '\r' or byte == '\n';
        if (line_break and in_break) continue;
        in_break = line_break;
        if (len == storage.len) return error.InvalidSessionName;
        storage[len] = if (line_break) ' ' else byte;
        len += 1;
    }
    const title = storage[0..len];
    if (!agent.session.validLabel(title)) return error.InvalidSessionName;
    return title;
}

const TitledSavedSource = struct {
    path: []const u8,
    id: []const u8,
    native: bool,
};

fn resolveTitledSavedSource(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: Io, dir: []const u8, cwd: []const u8, key: []const u8) !TitledSavedSource {
    if (key.len == 0 or std.mem.indexOfScalar(u8, key, 0) != null) return error.InvalidSession;
    // Request the existing native-file marker, not parent relationships.
    var titled_hints: agent.session.PickerParentHints = .{ .complete = false };
    const titled_rows = try agent.session.listPickerSessions(gpa, io, dir, cwd, &titled_hints);
    defer agent.session.freeSessions(gpa, titled_rows);
    defer titled_hints.deinit(gpa);
    const titled_index = switch (savedIdChoice(titled_rows, key)) {
        .row => |index| index,
        .ambiguous => return error.AmbiguousSession,
        .missing => return error.SelectedSessionNotFound,
    };
    const titled_header = titled_rows[titled_index];
    return .{
        .path = try arena.dupe(u8, titled_header.path),
        .id = try arena.dupe(u8, titled_header.id),
        .native = titled_header.picker_title_stat != null,
    };
}

fn verifyTitledSavedSource(store: *const agent.session.Store, picked: TitledSavedSource) !void {
    const sess = &store.session;
    const titled_save_path = store.path orelse return error.SessionChanged;
    if (sess.foreign_source) return error.SessionChanged;
    if (picked.native) {
        if (!store.exists or !std.mem.eql(u8, titled_save_path, picked.path) or !std.mem.eql(u8, sess.id, picked.id))
            return error.SessionChanged;
    } else {
        const titled_parent_path = sess.parent_session orelse return error.SessionChanged;
        if (store.exists or std.mem.eql(u8, titled_save_path, picked.path) or !std.mem.eql(u8, titled_parent_path, picked.path))
            return error.SessionChanged;
    }
}

const LineResumeChoice = union(enum) {
    row: usize,
    ambiguous,
    missing,
};

fn lineResumeChoice(sessions: []const agent.session.SessionInfo, token: []const u8) LineResumeChoice {
    if (std.fmt.parseInt(usize, token, 10)) |n| {
        if (n > 0 and n <= sessions.len) return .{ .row = n - 1 };
    } else |_| {}
    return savedIdChoice(sessions, token);
}

fn savedIdChoice(sessions: []const agent.session.SessionInfo, token: []const u8) LineResumeChoice {
    var exact: ?usize = null;
    var prefix: ?usize = null;
    var ambiguous_prefix = false;
    for (sessions, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.id, token)) {
            if (exact != null) return .ambiguous;
            exact = index;
        } else if (std.mem.startsWith(u8, entry.id, token)) {
            if (prefix != null) ambiguous_prefix = true;
            prefix = index;
        }
    }
    if (exact) |index| return .{ .row = index };
    if (ambiguous_prefix) return .ambiguous;
    if (prefix) |index| return .{ .row = index };
    return .missing;
}

/// Keep the same buffered stdin reader for the picker and the REPL. Opening
/// a second reader would lose already-buffered commands in interactive pipes.
fn selectSession(
    gpa: std.mem.Allocator,
    io: Io,
    reader: *Io.Reader,
    sessions: []const agent.session.SessionInfo,
    parent_hints: *const agent.session.PickerParentHints,
    fullscreen: bool,
    keybindings_source: tui.keys.Source,
    title_scope: ?coding.pickers.SavedTitleScope,
) !?usize {
    if (fullscreen and sessions.len <= 20000) select: {
        const keys = try keybindings_source.load(gpa, io);
        try tui.render.writeAll(io, "\x1b[?1049h\x1b[H" ++ tui.input.enable_paste);
        defer tui.render.writeAll(io, tui.input.disable_paste ++ "\x1b[?1049l") catch {};
        const choice = coding.pickers.savedSessionWithTitles(gpa, io, reader, sessions, parent_hints, keys.resume_keys, keys.picker_moves, title_scope) catch |err| switch (err) {
            error.PickerUnavailable => break :select,
            else => return err,
        };
        return choice;
    }
    try printSessions(gpa, io, sessions, false);
    while (true) {
        try tui.render.writeAll(io, "Resume number or ID (blank cancels)> ");
        const raw = tui.input.line(reader, gpa) catch |err| switch (err) {
            error.EndOfStream => return null,
            else => return err,
        };
        defer gpa.free(raw);
        const token = std.mem.trim(u8, raw, " \r\n\t");
        if (token.len == 0) return null;
        switch (lineResumeChoice(sessions, token)) {
            .row => |index| return index,
            .ambiguous => try tui.render.printLine(io, "Ambiguous ID. Choose a number."),
            .missing => try tui.render.printLine(io, "No matching session."),
        }
    }
}

fn listModels(arena: std.mem.Allocator, io: Io, cli: coding.args.Args) !void {
    const native_ant_ling = try ai.ant_ling.explicitProvider(cli.provider);
    const catalog = try coding.models.Catalog.load(arena, io, cli.models_file);
    const native_list: ?[]coding.models.Model = if (native_ant_ling) try coding.models.nativeAntLingModels(arena) else null;
    if (cli.explain_model) |reference| {
        const source: []const coding.models.Model = if (native_list) |items| items else catalog.models;
        return coding.model_listing.explain(arena, io, source, reference, cli.provider, cli.mode == .json);
    }
    const provider = if (cli.provider) |name| catalog.providerName(name) orelse return error.UnknownProvider else null;
    const list = native_list orelse try catalog.providerModels(arena, provider);
    const choices = try coding.models.scope(arena, list, cli.models);
    if (cli.model_search) |style| {
        return coding.model_listing.show(arena, io, choices, style, cli.list_models_query orelse "", cli.mode == .json);
    }
    for (choices) |choice| {
        const m = choice.model;
        if (cli.list_models_query) |q| if (!coding.models.matches(m, q)) continue;
        if (cli.mode == .json) {
            try tui.render.writeAll(io, try std.json.Stringify.valueAlloc(arena, m, .{ .emit_null_optional_fields = false }));
            try tui.render.writeAll(io, "\n");
            continue;
        }
        var buf: [640]u8 = undefined;
        const line = try std.fmt.bufPrint(&buf, "{s}/{s}\t{s}", .{ m.provider, m.id, m.name });
        try tui.render.printLine(io, line);
    }
}

// Limit raw and expanded text separately. Do not accumulate an unbounded
// number of individually valid 2 MiB files in the startup arena.
const Redirect = enum { none, output_only, pipe_input };

fn redirectMode(input_terminal: bool, output_terminal: bool, explicit_reader: bool) Redirect {
    if (explicit_reader) return .none;
    if (!input_terminal) return .pipe_input;
    return if (output_terminal) .none else .output_only;
}

test "alias launch admits only an explicit foreground canonical Responses grant" {
    const t = std.testing;
    const explicit: coding.args.Args = .{
        .provider = "openai",
        .api = "openai-responses",
        .model = "fixture-physical",
        .register_model_alias = "quick",
        .no_tools = true,
        .no_mcp = true,
    };
    try t.expectEqualStrings("fixture-physical", try aliasLaunchModel(explicit));
    var wrong = explicit;
    wrong.model = null;
    try t.expectError(error.ModelAliasRequiresExplicitPhysicalModel, aliasLaunchModel(wrong));
    wrong = explicit;
    wrong.provider = null;
    try t.expectError(error.ModelAliasRequiresCanonicalResponses, aliasLaunchModel(wrong));
    wrong = explicit;
    wrong.api = "openai-completions";
    try t.expectError(error.ModelAliasRequiresCanonicalResponses, aliasLaunchModel(wrong));
    wrong = explicit;
    wrong.mode = .rpc;
    try t.expectError(error.ModelAliasRequiresForeground, aliasLaunchModel(wrong));
    wrong = explicit;
    wrong.no_mcp = false;
    try t.expectError(error.ModelAliasRequiresNoTools, aliasLaunchModel(wrong));
    try checkAliasNativeRoute(.openai, true, false, null, false);
    try t.expectError(error.ModelAliasRequiresCanonicalResponses, checkAliasNativeRoute(.openai, true, false, ai.providers.defaultBaseUrl(.openai), false));
    try t.expectError(error.ModelAliasRequiresCanonicalResponses, checkAliasNativeRoute(.openai, true, true, null, false));
    try t.expectError(error.ModelAliasRequiresCanonicalResponses, checkAliasNativeRoute(.openai, true, false, null, true));
    try t.expectError(error.ModelAliasRequiresCanonicalResponses, checkAliasNativeRoute(.mock, true, false, null, false));
}

test "titled bare session rejects native and Pi swaps after catalogue selection" {
    const t = std.testing;
    const gpa = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const directory = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const project = "fictional-title-project";
    const key = "owned-title-id";
    const chosen_file = "chosen-title.jsonl";
    const neighbor_file = "neighbor-title.jsonl";
    const chosen_path = try std.fs.path.join(gpa, &.{ directory, chosen_file });
    defer gpa.free(chosen_path);

    const native =
        \\{"type":"header","id":"owned-title-id","cwd":"fictional-title-project","name":"Fictional title","tipId":"native-row"}
        \\{"type":"message","id":"native-row","parentId":null,"role":"user","content":"fictional native text"}
        \\
    ;
    const pi_archive =
        \\{"type":"session","version":3,"id":"owned-title-id","cwd":"fictional-title-project"}
        \\{"type":"message","id":"pi-row","parentId":null,"message":{"role":"user","content":"fictional Pi text"}}
        \\
    ;
    const neighbor =
        \\{"type":"header","id":"neighbor-title-id","cwd":"fictional-title-project","name":"Keep this title"}
        \\
    ;
    const Fixture = struct {
        fn put(io_arg: Io, dir_arg: Io.Dir, file_name: []const u8, bytes: []const u8) !void {
            const file = try dir_arg.createFile(io_arg, file_name, .{});
            defer file.close(io_arg);
            try file.writeStreamingAll(io_arg, bytes);
        }
    };
    try Fixture.put(io, tmp.dir, neighbor_file, neighbor);

    for ([_]struct { catalogued: []const u8, replacement: []const u8, native_header: bool }{
        .{ .catalogued = native, .replacement = pi_archive, .native_header = true },
        .{ .catalogued = pi_archive, .replacement = native, .native_header = false },
    }) |fixture_case| {
        try Fixture.put(io, tmp.dir, chosen_file, fixture_case.catalogued);
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const picked = try resolveTitledSavedSource(gpa, scratch.allocator(), io, directory, project, key);
        try t.expectEqualStrings(chosen_path, picked.path);
        try t.expectEqualStrings(key, picked.id);
        try t.expectEqual(fixture_case.native_header, picked.native);

        try tmp.dir.deleteFile(io, chosen_file);
        try Fixture.put(io, tmp.dir, chosen_file, fixture_case.replacement);
        var adopted = try agent.session.Store.open(gpa, io, project, directory, .{
            .source = picked.path,
            .require_existing = true,
            .project_only = true,
            .expected_source_id = picked.id,
            .defer_generated_title_only = true,
        });
        defer adopted.deinit();
        try t.expectEqual(!fixture_case.native_header, adopted.exists);
        if (picked.native) {
            try t.expectEqualStrings(chosen_path, adopted.session.parent_session.?);
            try t.expect(!std.mem.eql(u8, chosen_path, adopted.path.?));
        } else {
            try t.expectEqualStrings(chosen_path, adopted.path.?);
            try t.expectEqualStrings(key, adopted.session.id);
        }
        try t.expectError(error.SessionChanged, verifyTitledSavedSource(&adopted, picked));

        const still_selected = try tmp.dir.readFileAlloc(io, chosen_file, gpa, .limited(4096));
        defer gpa.free(still_selected);
        try t.expectEqualStrings(fixture_case.replacement, still_selected);
        const still_neighbor = try tmp.dir.readFileAlloc(io, neighbor_file, gpa, .limited(4096));
        defer gpa.free(still_neighbor);
        try t.expectEqualStrings(neighbor, still_neighbor);
        {
            const listing = try tmp.dir.openDir(io, ".", .{ .iterate = true });
            defer listing.close(io);
            var names = listing.iterate();
            var count: usize = 0;
            while (try names.next(io)) |entry| {
                try t.expect(entry.kind == .file);
                try t.expect(std.mem.eql(u8, entry.name, chosen_file) or std.mem.eql(u8, entry.name, neighbor_file));
                count += 1;
            }
            try t.expectEqual(@as(usize, 2), count);
        }
        try tmp.dir.deleteFile(io, chosen_file);
    }
}

test "plain resume prefers a unique exact ID without changing numeric or ambiguous selection" {
    const Info = agent.session.SessionInfo;
    const rows = [_]Info{
        .{ .path = "longer.jsonl", .id = "ref-next", .name = "Same title" },
        .{ .path = "exact.jsonl", .id = "ref", .name = "Same title" },
        .{ .path = "sibling.jsonl", .id = "ref-sibling", .name = "Same title" },
        .{ .path = "number-named.jsonl", .id = "1", .name = "Number ID" },
        .{ .path = "out-of-range-number-named.jsonl", .id = "99", .name = "Number ID" },
        .{ .path = "duplicate.jsonl", .id = "ref", .name = "Same title" },
    };
    const base = rows[0..5];
    const Sample = struct {
        sessions: []const Info,
        token: []const u8,
        expected: LineResumeChoice,
    };
    for ([_]Sample{
        .{ .sessions = base, .token = "ref", .expected = .{ .row = 1 } },
        .{ .sessions = &rows, .token = "ref", .expected = .ambiguous },
        .{ .sessions = base, .token = "re", .expected = .ambiguous },
        .{ .sessions = base, .token = "ref-n", .expected = .{ .row = 0 } },
        .{ .sessions = base, .token = "1", .expected = .{ .row = 0 } },
        .{ .sessions = base, .token = "99", .expected = .{ .row = 4 } },
        .{ .sessions = base, .token = "Ref", .expected = .missing },
        .{ .sessions = base, .token = "missing", .expected = .missing },
    }) |sample| {
        try std.testing.expectEqualDeep(sample.expected, lineResumeChoice(sample.sessions, sample.token));
    }
}

test "settled foreground mock keeps done when final terminal presentation fails" {
    const t = std.testing;
    const gpa = t.allocator;
    if (@import("builtin").os.tag == .windows and (Io.File.stdout().isTty(t.io) catch true)) return error.SkipZigTest;

    const State = tui.capabilities.ProgramState;
    const Capture = struct {
        const reply = "fictional committed assistant response";
        threadlocal var active: ?*@This() = null;

        backing: Io,
        reject_final: bool,
        status: [2]State = undefined,
        status_len: usize = 0,
        presentation: [160]u8 = undefined,
        presentation_len: usize = 0,
        refused: usize = 0,
        already_working: bool = false,
        delivered_done_after_fault: bool = false,

        fn operate(userdata: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
            const self = active.?;
            if (operation == .file_write_streaming) {
                const stream = operation.file_write_streaming;
                if (stream.file.handle == Io.File.stdout().handle)
                    return .{ .file_write_streaming = self.write(stream) };
            }
            return self.backing.vtable.operate(userdata, operation);
        }

        fn write(self: *@This(), stream: Io.Operation.FileWriteStreaming) Io.Operation.FileWriteStreaming.Result {
            var buffer: [160]u8 = undefined;
            var writer: Io.Writer = .fixed(&buffer);
            writer.writeAll(stream.header) catch return error.InputOutput;
            if (stream.data.len != 0) {
                const last = stream.data.len - 1;
                for (stream.data[0..last]) |part| writer.writeAll(part) catch return error.InputOutput;
                const repeated = stream.data[last];
                if (repeated.len != 0) for (0..stream.splat) |_| writer.writeAll(repeated) catch return error.InputOutput;
            }
            const bytes = writer.buffered();
            for (std.meta.tags(State)) |status| {
                if (!std.mem.eql(u8, bytes, status.encode())) continue;
                if (self.status_len == self.status.len) return error.InputOutput;
                self.status[self.status_len] = status;
                self.status_len += 1;
                if (status == .done and self.refused == 1) self.delivered_done_after_fault = true;
                return bytes.len;
            }
            if (self.reject_final and self.refused == 0 and std.mem.eql(u8, bytes, reply)) {
                self.already_working = self.status_len == 1 and self.status[0] == .working;
                self.refused += 1;
                return error.BrokenPipe;
            }
            if (bytes.len > self.presentation.len - self.presentation_len) return error.InputOutput;
            @memcpy(self.presentation[self.presentation_len..][0..bytes.len], bytes);
            self.presentation_len += bytes.len;
            return bytes.len;
        }

        fn cancelBeforeRequest(_: ?*anyopaque) anyerror!void {
            return error.Aborted;
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const directory = path_buf[0..try tmp.dir.realPath(t.io, &path_buf)];
    const prompt_text = "fictional input for the status fixture";
    const reply_script = "[{\"content\":\"" ++ Capture.reply ++ "\"}]";
    var vtable = t.io.vtable.*;
    vtable.operate = Capture.operate;
    const io: Io = .{ .userdata = t.io.userdata, .vtable = &vtable };

    for ([_]struct {
        id: []const u8,
        script: []const u8 = reply_script,
        end_state: ?State = .done,
        expected_text: []const u8 = Capture.reply ++ "\n",
        rows: usize = 2,
        requests: usize = 1,
        reject_final: bool = false,
        turn_limit: usize = 2,
        cancel: bool = false,
    }{
        .{ .id = "status-late-refusal", .expected_text = "", .reject_final = true },
        .{ .id = "status-ordinary-success" },
        .{ .id = "status-disabled-success", .end_state = null },
        .{ .id = "status-turn-limit", .end_state = .failed, .expected_text = "Turn limit reached without a final answer.\n", .rows = 1, .requests = 0, .turn_limit = 0 },
        .{ .id = "status-model-failure", .script = "[{\"failure\":\"interrupted\"}]", .end_state = .failed, .expected_text = "Turn failed: IncompleteStream\n", .rows = 0 },
        .{ .id = "status-cancelled", .end_state = .idle, .expected_text = "Model request cancelled.\n", .rows = 0, .requests = 0, .cancel = true },
    }) |scenario| {
        var capture: Capture = .{ .backing = t.io, .reject_final = scenario.reject_final };
        try t.expect(Capture.active == null);
        Capture.active = &capture;
        defer Capture.active = null;

        var store = try agent.session.Store.open(gpa, t.io, directory, directory, .{ .session_id = scenario.id });
        defer store.deinit();
        var scripted = try ai.mock.MockModel.loadFromJson(gpa, scenario.script);
        defer scripted.deinit(gpa);
        const cfg: agent.AgentConfig = .{
            .max_turns = scenario.turn_limit,
            .before_request = if (scenario.cancel) Capture.cancelBeforeRequest else null,
            .tool_filter = .{ .no_tools = true },
        };
        const result = runOne(gpa, io, directory, scripted.client(), &store, prompt_text, cfg, false, false, .{}, false, false, false, false, .{
            .io = io,
            .enabled = scenario.end_state != null,
        }, .{});
        if (scenario.reject_final) {
            try t.expectError(error.WriteFailed, result);
            try t.expectEqual(@as(usize, 1), capture.refused);
            try t.expect(capture.already_working and capture.delivered_done_after_fault);
        } else {
            try result;
            try t.expectEqual(@as(usize, 0), capture.refused);
        }
        try t.expectEqualStrings(scenario.expected_text, capture.presentation[0..capture.presentation_len]);
        if (scenario.end_state) |end_state| {
            try t.expectEqualSlices(State, &.{ .working, end_state }, capture.status[0..capture.status_len]);
        } else try t.expectEqual(@as(usize, 0), capture.status_len);
        try t.expectEqual(scenario.requests, scripted.index);
        try t.expectEqual(scenario.rows != 0, store.exists);
        try store.ensureCurrent(t.io);
        if (scenario.rows != 0) {
            try t.expect(!store.session.dirty);
            var loaded = try agent.session.Session.load(gpa, t.io, store.path.?);
            defer loaded.deinit();
            try t.expectEqual(scenario.rows, loaded.entries.items.len);
            try t.expectEqualStrings(prompt_text, loaded.entries.items[0].content);
            try t.expectEqualStrings(loaded.entries.items[scenario.rows - 1].id, loaded.lastEntryId().?);
            if (scenario.rows == 2) {
                try t.expectEqualStrings("assistant", loaded.entries.items[1].role);
                try t.expectEqualStrings(Capture.reply, loaded.entries.items[1].content);
                try t.expectEqualStrings(loaded.entries.items[0].id, loaded.entries.items[1].parent_id.?);
            }
        } else {
            try t.expectEqual(@as(usize, 0), store.session.entries.items.len);
        }
    }
}

test "print mode respects either redirected stream without reading a terminal" {
    const t = std.testing;
    try t.expectEqual(Redirect.none, redirectMode(true, true, false));
    try t.expectEqual(Redirect.output_only, redirectMode(true, false, false));
    for ([_]bool{ true, false }) |output| {
        try t.expectEqual(Redirect.pipe_input, redirectMode(false, output, false));
        try t.expectEqual(Redirect.none, redirectMode(false, output, true));
        try t.expectEqual(Redirect.none, redirectMode(true, output, true));
    }
}

const PromptBudget = struct {
    const max_bytes = 8 * 1024 * 1024;
    remaining: usize = max_bytes,

    fn add(self: *PromptBudget, len: usize) !void {
        if (len > self.remaining) return error.PromptTooLarge;
        self.remaining -= len;
    }
};

// Legacy bare names append a rendered template; paths register commands only.
fn appendInitialTemplates(
    arena: std.mem.Allocator,
    snapshot: *const coding.resources.Snapshot,
    names: []const []const u8,
    model: []const u8,
    vendor: []const u8,
    parts: *std.ArrayList([]const u8),
    budget: *PromptBudget,
) !bool {
    var template_at_front = false;
    for (names) |arg| {
        if (try snapshot.initialTemplate(arena, arg, model, vendor)) |text| {
            try budget.add(text.len);
            if (parts.items.len == 0) template_at_front = true;
            try parts.append(arena, text);
        }
    }
    return template_at_front;
}

fn expandInitialPrompt(
    live: *const coding.live_state.LiveState,
    arena: std.mem.Allocator,
    raw: []const u8,
    vendor: []const u8,
    initial_template_at_front: bool,
) ![]const u8 {
    if (!initial_template_at_front) return coding.live_state.expand(live, arena, raw, vendor);
    // A leading slash in an already rendered template is data, not another lookup.
    if (tui.input.containsLogin(raw)) return error.LoginCommandInPrompt;
    return raw;
}

fn preparePrompts(
    arena: std.mem.Allocator,
    live: *const coding.live_state.LiveState,
    vendor: []const u8,
    initial_parts: []const []const u8,
    sequence: []const []const u8,
    max_turns: usize,
    initial_template_at_front: bool,
) ![]const []const u8 {
    const count = @max(1, sequence.len);
    if (count > max_turns) return error.TurnLimit;
    const prompts = try arena.alloc([]const u8, count);
    var budget = PromptBudget{};
    for (prompts, 0..) |*slot, i| {
        const raw = if (i != 0)
            sequence[i]
        else if (sequence.len != 0)
            try std.mem.join(arena, "\n", initial_parts)
        else
            try joinMessages(arena, initial_parts);
        slot.* = try expandInitialPrompt(live, arena, raw, vendor, i == 0 and initial_template_at_front);
        if (std.mem.trim(u8, slot.*, " \r\n\t").len == 0) return error.ExpectedPrompt;
        try budget.add(slot.len);
    }
    return prompts;
}

fn joinMessages(arena: std.mem.Allocator, msgs: []const []const u8) ![]const u8 {
    if (msgs.len == 0) return "";
    if (msgs.len == 1) return msgs[0];
    var out: std.ArrayList(u8) = .empty;
    for (msgs, 0..) |m, i| {
        if (i > 0) try out.append(arena, ' ');
        try out.appendSlice(arena, m);
    }
    return try out.toOwnedSlice(arena);
}

fn readLine(reader: *Io.File.Reader, arena: std.mem.Allocator) ![]u8 {
    return tui.input.line(&reader.interface, arena);
}

test "startup named prompt templates keep their rendered text without a second lookup" {
    const t = std.testing;
    var memory = std.heap.ArenaAllocator.init(t.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const generated = "/second kept";
    var snapshot: coding.resources.Snapshot = .{
        .arena = .init(t.allocator),
        .opts = .{},
        .cwd = "fictional workspace",
        .agent_dir = null,
        .commands = &.{},
        .templates = &.{
            .{ .name = "first", .path = "first.md", .content = generated },
            .{ .name = "second", .path = "second.md", .content = "second body: $1" },
            .{ .name = "blocked", .path = "blocked.md", .content = "/login\u{00a0}fictional-marker" },
        },
        .found = &.{},
        .context_count = 0,
        .context_prompt = "",
        .base = "",
        .bare_template_paths = &.{"registered-directory"},
    };
    defer snapshot.deinit();
    var cfg: agent.AgentConfig = .{};
    var owned_system: ?[]u8 = null;
    var owned_context: ?[]u8 = null;
    var display: ?[]const u8 = null;
    var display_owned = false;
    const live: coding.live_state.LiveState = .{
        .gpa = t.allocator,
        .io = t.io,
        .cwd = snapshot.cwd,
        .agent_dir = null,
        .snapshot = &snapshot,
        .agent_cfg = &cfg,
        .owned_system = &owned_system,
        .owned_context = &owned_context,
        .model_display = &display,
        .model_display_owned = &display_owned,
    };

    var parts: std.ArrayList([]const u8) = .empty;
    var budget: PromptBudget = .{};
    const paths_only = [_][]const u8{ "./registered.md", "registered-directory" };
    try t.expect(!(try appendInitialTemplates(arena, &snapshot, &paths_only, "", "fictional", &parts, &budget)));
    try t.expectEqual(@as(usize, 0), parts.items.len);
    try t.expect(try appendInitialTemplates(arena, &snapshot, &.{"first"}, "", "fictional", &parts, &budget));
    try t.expectEqual(@as(usize, 1), parts.items.len);
    try t.expectEqualStrings(generated, try expandInitialPrompt(&live, arena, try joinMessages(arena, parts.items), "fictional", true));

    const sequence = [_][]const u8{ "first sequence piece", "/second next" };
    try parts.append(arena, sequence[0]);
    const turns = try preparePrompts(arena, &live, "fictional", parts.items, &sequence, 2, true);
    try t.expectEqual(@as(usize, 2), turns.len);
    try t.expectEqualStrings(generated ++ "\nfirst sequence piece", turns[0]);
    try t.expectEqualStrings("second body: next", turns[1]);

    // The same bytes supplied at the front by the user still select the
    // second template, even when later pieces came from a rendered template.
    parts.clearRetainingCapacity();
    try parts.append(arena, generated);
    try t.expect(!(try appendInitialTemplates(arena, &snapshot, &.{"first"}, "", "fictional", &parts, &budget)));
    const raw_turn = try preparePrompts(arena, &live, "fictional", parts.items, &.{}, 1, false);
    try t.expectEqualStrings("second body: kept", raw_turn[0]);

    parts.clearRetainingCapacity();
    try t.expect(try appendInitialTemplates(arena, &snapshot, &.{"blocked"}, "", "fictional", &parts, &budget));
    try t.expectError(error.LoginCommandInPrompt, preparePrompts(arena, &live, "fictional", parts.items, &.{}, 1, true));
    try t.expectError(error.LoginCommandInPrompt, expandInitialPrompt(&live, arena, "/blocked", "fictional", false));
}

const ComposerChooserOwner = struct {
    store: *const agent.session.Store,
    id: []u8,
    tip: ?[]u8,

    fn capture(a: std.mem.Allocator, store: *const agent.session.Store) !ComposerChooserOwner {
        const id = try a.dupe(u8, store.session.id);
        errdefer a.free(id);
        return .{
            .store = store,
            .id = id,
            .tip = if (store.session.tip_id) |tip| try a.dupe(u8, tip) else null,
        };
    }

    fn matches(self: *const ComposerChooserOwner, store: *const agent.session.Store) bool {
        if (self.store != store or !std.mem.eql(u8, self.id, store.session.id)) return false;
        const tip = store.session.tip_id;
        if (self.tip) |wanted| return std.mem.eql(u8, wanted, tip orelse return false);
        return tip == null;
    }
};

fn clearChooserOwner(a: std.mem.Allocator, active: *?ComposerChooserOwner) void {
    if (active.*) |owner| {
        a.free(owner.id);
        if (owner.tip) |tip| a.free(tip);
        active.* = null;
    }
}

fn retainRefusedFollowUpDraft(next_draft: *?[]u8, input_text: *?[]u8) void {
    std.debug.assert(next_draft.* == null);
    next_draft.* = input_text.* orelse unreachable;
    input_text.* = null;
}

test "interrupted foreground stream keeps idle when pending literal tail cannot be printed" {
    const t = std.testing;
    const gpa = t.allocator;
    if (@import("builtin").os.tag == .windows and (Io.File.stdout().isTty(t.io) catch true)) return error.SkipZigTest;

    const State = tui.capabilities.ProgramState;
    const StreamFixture = struct {
        const wire = "before\n~~~text\nbody\n~~";
        const projected_prefix = "before\n~~~text\n|> body\n";

        final_error: ?anyerror,
        requests: usize = 0,
        part_accepted: bool = false,

        fn client(self: *@This()) ai.ModelClient {
            return .{ .ptr = self, .completeFn = complete, .streamFn = stream };
        }

        fn complete(_: *anyopaque, _: std.mem.Allocator, _: []const ai.ChatMessage, _: []const u8) anyerror!ai.ModelResponse {
            return error.ExpectedStreamingFixture;
        }

        fn stream(ptr: *anyopaque, a: std.mem.Allocator, _: []const ai.ChatMessage, _: []const u8, sink: ai.sse.Sink) anyerror!ai.ModelResponse {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.requests += 1;
            try sink.emit(wire);
            self.part_accepted = true;
            if (self.final_error) |err| return err;
            return .{ .content = try a.dupe(u8, wire), .tool_calls = &.{} };
        }
    };
    const Capture = struct {
        threadlocal var active: ?*@This() = null;

        backing: Io,
        script: *const StreamFixture,
        reject_tail: bool,
        states: [2]State = undefined,
        state_len: usize = 0,
        presentation: [192]u8 = undefined,
        presentation_len: usize = 0,
        refusals: usize = 0,
        fault_after_part: bool = false,
        terminal_status_after_fault: bool = false,

        fn operate(userdata: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
            const self = active.?;
            if (operation == .file_write_streaming) {
                const part = operation.file_write_streaming;
                if (part.file.handle == Io.File.stdout().handle)
                    return .{ .file_write_streaming = self.write(part) };
            }
            return self.backing.vtable.operate(userdata, operation);
        }

        fn write(self: *@This(), part: Io.Operation.FileWriteStreaming) Io.Operation.FileWriteStreaming.Result {
            var buffer: [192]u8 = undefined;
            var writer: Io.Writer = .fixed(&buffer);
            writer.writeAll(part.header) catch return error.InputOutput;
            if (part.data.len != 0) {
                const last = part.data.len - 1;
                for (part.data[0..last]) |bytes| writer.writeAll(bytes) catch return error.InputOutput;
                const repeated = part.data[last];
                if (repeated.len != 0) for (0..part.splat) |_| writer.writeAll(repeated) catch return error.InputOutput;
            }
            const bytes = writer.buffered();
            for (std.meta.tags(State)) |value| {
                if (!std.mem.eql(u8, bytes, value.encode())) continue;
                if (self.state_len == self.states.len) return error.InputOutput;
                self.states[self.state_len] = value;
                self.state_len += 1;
                if (self.refusals == 1 and (value == .idle or value == .failed))
                    self.terminal_status_after_fault = true;
                return bytes.len;
            }
            if (self.reject_tail and self.refusals == 0 and std.mem.eql(u8, bytes, "~~")) {
                self.fault_after_part = self.script.part_accepted and self.state_len == 1 and self.states[0] == .working and
                    std.mem.eql(u8, self.presentation[0..self.presentation_len], StreamFixture.projected_prefix);
                self.refusals += 1;
                return error.BrokenPipe;
            }
            if (bytes.len > self.presentation.len - self.presentation_len) return error.InputOutput;
            @memcpy(self.presentation[self.presentation_len..][0..bytes.len], bytes);
            self.presentation_len += bytes.len;
            return bytes.len;
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const directory = path_buf[0..try tmp.dir.realPath(t.io, &path_buf)];
    const prompt_text = "fictional interrupted stream fixture";
    var vtable = t.io.vtable.*;
    vtable.operate = Capture.operate;
    const io: Io = .{ .userdata = t.io.userdata, .vtable = &vtable };

    for ([_]struct {
        id: []const u8,
        final_error: ?anyerror,
        end_state: State,
        refuse_tail: bool = false,
        expected_suffix: []const u8,
    }{
        .{ .id = "status-cancel-tail-refused", .final_error = error.Aborted, .end_state = .idle, .refuse_tail = true, .expected_suffix = "" },
        .{ .id = "status-cancel-tail-delivered", .final_error = error.Aborted, .end_state = .idle, .expected_suffix = "~~\nModel request cancelled.\n" },
        .{ .id = "status-interrupted-tail-refused", .final_error = error.IncompleteStream, .end_state = .failed, .refuse_tail = true, .expected_suffix = "" },
        .{ .id = "status-interrupted-tail-delivered", .final_error = error.IncompleteStream, .end_state = .failed, .expected_suffix = "~~\nTurn failed: IncompleteStream\n" },
        .{ .id = "status-stream-success", .final_error = null, .end_state = .done, .expected_suffix = "|> ~~\n" },
    }) |scenario| {
        var scripted: StreamFixture = .{ .final_error = scenario.final_error };
        var capture: Capture = .{ .backing = t.io, .script = &scripted, .reject_tail = scenario.refuse_tail };
        try t.expect(Capture.active == null);
        Capture.active = &capture;
        defer Capture.active = null;
        var store = try agent.session.Store.open(gpa, t.io, directory, directory, .{ .session_id = scenario.id });
        defer store.deinit();
        const cfg: agent.AgentConfig = .{
            .stream = true,
            .max_turns = 2,
            .tool_filter = .{ .no_tools = true },
        };
        const completion = runOne(gpa, io, directory, scripted.client(), &store, prompt_text, cfg, false, false, tui.markdown.CodeIndent.parse("|> ").?, false, false, false, false, .{
            .io = io,
            .enabled = true,
        }, .{});
        if (scenario.refuse_tail) {
            try t.expectError(error.WriteFailed, completion);
            try t.expectEqual(@as(usize, 1), capture.refusals);
            try t.expect(capture.fault_after_part and capture.terminal_status_after_fault);
        } else {
            try completion;
            try t.expectEqual(@as(usize, 0), capture.refusals);
        }
        const delivered = capture.presentation[0..capture.presentation_len];
        try t.expect(std.mem.startsWith(u8, delivered, StreamFixture.projected_prefix));
        try t.expectEqualStrings(scenario.expected_suffix, delivered[StreamFixture.projected_prefix.len..]);
        try t.expectEqualSlices(State, &.{ .working, scenario.end_state }, capture.states[0..capture.state_len]);
        try t.expectEqual(@as(usize, 1), scripted.requests);
        try t.expect(scripted.part_accepted);
        try store.ensureCurrent(t.io);
        if (scenario.final_error == null) {
            try t.expect(store.exists and !store.session.dirty);
            var loaded = try agent.session.Session.load(gpa, t.io, store.path.?);
            defer loaded.deinit();
            try t.expectEqual(@as(usize, 2), loaded.entries.items.len);
            try t.expectEqualStrings(prompt_text, loaded.entries.items[0].content);
            try t.expectEqualStrings("assistant", loaded.entries.items[1].role);
            try t.expectEqualStrings(StreamFixture.wire, loaded.entries.items[1].content);
            try t.expectEqualStrings(loaded.entries.items[1].id, loaded.lastEntryId().?);
        } else {
            try t.expect(!store.exists);
            try t.expectEqual(@as(usize, 0), store.session.entries.items.len);
        }
    }
}

test "parked composer owner refuses another store or a changed exact leaf" {
    const t = std.testing;
    const a = t.allocator;
    var active: agent.session.Store = .{ .session = try agent.session.Session.init(a, "fictional-owner", "."), .dir = "." };
    defer active.deinit();
    var other: agent.session.Store = .{ .session = try agent.session.Session.init(a, "fictional-owner", "."), .dir = "." };
    defer other.deinit();
    const entry: agent.session.SessionEntry = .{ .id = "", .parent_id = null, .role = "user", .content = "fictional original" };
    const original = try active.session.append(entry);
    _ = try other.session.append(entry);
    var owner: ?ComposerChooserOwner = try ComposerChooserOwner.capture(a, &active);
    defer clearChooserOwner(a, &owner);
    try t.expect(owner.?.matches(&active));
    try t.expect(!owner.?.matches(&other));

    _ = try active.session.append(.{ .id = "", .parent_id = original, .role = "assistant", .content = "fictional new leaf" });
    try t.expect(!owner.?.matches(&active));

    var no_leaf: agent.session.Store = .{ .session = try agent.session.Session.init(a, "fictional-empty", "."), .dir = "." };
    defer no_leaf.deinit();
    var empty: ?ComposerChooserOwner = try ComposerChooserOwner.capture(a, &no_leaf);
    defer clearChooserOwner(a, &empty);
    try t.expect(empty.?.matches(&no_leaf));
    _ = try no_leaf.session.append(entry);
    try t.expect(!empty.?.matches(&no_leaf));
}

test "refused foreground follow-up reuses the owned draft without allocating" {
    const t = std.testing;
    const sample = "  fictional follow-up\nkeep these bytes  ";
    var storage: [4096]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    const a = fixed.allocator();
    var held: coding.followup_drafts.Queue = .{};
    defer held.deinit(a);
    for (0..16) |_| try held.stage(a, "already held", "fictional-owner", "fictional-tip");
    const latest = held.latestForReview("fictional-owner", "fictional-tip").?;

    const reserve = try a.alloc(u8, storage.len - fixed.end_index - sample.len);
    defer a.free(reserve);
    const original = try a.dupe(u8, sample);
    var input_text: ?[]u8 = original;
    defer if (input_text) |text| a.free(text);
    var next_draft: ?[]u8 = null;
    defer if (next_draft) |draft| a.free(draft);

    try t.expectError(error.FollowUpDraftQueueFull, held.stage(a, original, "fictional-owner", "fictional-tip"));
    try t.expectError(error.OutOfMemory, a.dupe(u8, original));
    {
        retainRefusedFollowUpDraft(&next_draft, &input_text);
        try t.expect(input_text == null);
        try t.expectEqual(@as(usize, 16), held.len());
        try t.expect(held.latestForReview("fictional-owner", "fictional-tip").?.ptr == latest.ptr);
        const recovered = next_draft.?;
        next_draft = null;
        defer a.free(recovered);
        try t.expect(recovered.ptr == original.ptr);
        try t.expectEqualStrings(sample, recovered);
    }

    const reclaimed = try a.alloc(u8, sample.len);
    defer a.free(reclaimed);
    try t.expect(reclaimed.ptr == storage[storage.len - sample.len ..].ptr);
}

test "identity stable" {
    try std.testing.expect(std.mem.indexOf(u8, pi_zig.identity, "pi") != null);
}
