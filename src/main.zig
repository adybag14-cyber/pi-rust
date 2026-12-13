//! pi-zig CLI: full coding agent (print / interactive / json / rpc).
const std = @import("std");
const Io = std.Io;
const pi_zig = @import("pi_zig");

const config = pi_zig.config;
const ai = pi_zig.ai;
const agent = pi_zig.agent;
const tui = pi_zig.tui;
const coding = pi_zig.coding_agent;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const gpa = init.gpa;
    const io = init.io;
    const environ: *const std.process.Environ.Map = init.environ_map;

    const raw_args = try init.minimal.args.toSlice(arena);
    var cli = try coding.args.parseArgs(arena, raw_args);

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

    // Package manager subcommands
    if (cli.command) |cmd| {
        try runPackageCommand(gpa, io, environ, arena, cmd, cli.command_args.items);
        return;
    }

    const cwd = try std.process.currentPathAlloc(io, arena);

    // Upstream export is a local file operation, not a model request. Preserve
    // the older --session INPUT --export OUTPUT spelling as well.
    if (cli.export_path) |ep| {
        const upstream_export = cli.session == null and std.ascii.eqlIgnoreCase(std.fs.path.extension(ep), ".jsonl");
        const local_export = cli.session != null and cli.messages.items.len == 0 and cli.file_args.items.len == 0 and cli.prompt_templates.items.len == 0;
        if (upstream_export or local_export) {
            if (cli.messages.items.len > 1) return error.ExpectedSingleOutputPath;
            const input = if (upstream_export) ep else try agent.session.resolvePath(arena, io, try config.sessionDirForCwd(arena, environ, cwd, cli.session_dir), cli.session.?);
            const output = if (local_export) ep else if (cli.messages.items.len == 1) cli.messages.items[0] else try std.fmt.allocPrint(arena, "pi-session-{s}.html", .{std.fs.path.stem(input)});
            var archived = try agent.session.Session.load(gpa, io, input);
            defer archived.deinit();
            try coding.export_html.writeFile(gpa, io, &archived, input, output);
            try tui.render.printLine(io, try std.fmt.allocPrint(arena, "Exported to: {s}", .{output}));
            return;
        }
    }

    // Agent dir
    const agent_dir: ?[]const u8 = config.agentDir(arena, environ) catch null;

    // Project trust: default true; --no-approve disables project .pi resources
    const trust_project = cli.approve orelse true;

    // Settings
    var settings = try coding.settings.loadMergeTrusted(gpa, io, agent_dir, cwd, trust_project);
    defer settings.deinit(gpa);

    if (cli.list_models) {
        try listModels(io, cli.list_models_query);
        return;
    }

    // Resolve provider / model / keys
    // Parse provider/id only for recognized Pi providers; other model names may
    // contain slashes on an OpenAI-compatible custom host.
    if (cli.model) |model_id| {
        if (std.mem.indexOfScalar(u8, model_id, '/')) |slash| {
            const prefix = model_id[0..slash];
            if (ai.Provider.fromString(prefix)) |specified| {
                if (cli.provider) |p| if (ai.Provider.fromString(p) != specified) return error.ProviderMismatch;
                cli.provider = prefix;
                cli.model = model_id[slash + 1 ..];
            }
        }
        if (cli.model.?.len == 0) return error.InvalidModel;
    }
    const chosen_provider = cli.provider orelse settings.provider orelse environ.get(config.ENV_PROVIDER);
    if (chosen_provider) |p| if (ai.Provider.fromString(p) == null) return error.UnknownProvider;
    var provider = ai.resolveProvider(chosen_provider, environ);
    if (cli.mock_script == null) {
        if (environ.get(config.ENV_MOCK_SCRIPT)) |p| {
            cli.mock_script = p;
        }
    }
    if (cli.mock_script != null) provider = .mock;
    if ((cli.offline or provider == .mock) and cli.mock_script == null) {
        try tui.render.printLine(io, "error: --offline requires --mock-script <file> or PI_MOCK_SCRIPT");
        std.process.exit(2);
    }

    var model: ?[]const u8 = cli.model orelse settings.model orelse environ.get(config.ENV_MODEL) orelse ai.providers.defaultModel(provider);
    var provider_name: ?[]const u8 = try arena.dupe(u8, provider.name());

    var api_key = ai.resolveApiKey(provider, cli.api_key, environ);
    // credentials file fallback
    if (provider != .mock and api_key == null and agent_dir != null) {
        const key_name = switch (provider) {
            .openai => "OPENAI_API_KEY",
            .anthropic => "ANTHROPIC_API_KEY",
            .google => "GOOGLE_API_KEY",
            .mock => "PI_API_KEY",
        };
        if (try coding.settings.loadCredential(arena, io, agent_dir.?, key_name)) |k| {
            api_key = k;
        }
    }

    const custom_base = cli.base_url orelse if (provider == .openai) environ.get(config.ENV_OPENAI_BASE) else null;
    const base_url = custom_base orelse ai.providers.defaultBaseUrl(provider);
    const responses_api = if (cli.api) |api| blk: {
        if (provider != .openai) return error.ProviderMismatch;
        if (std.mem.eql(u8, api, "openai-responses")) break :blk true;
        if (std.mem.eql(u8, api, "openai-completions")) break :blk false;
        return error.UnknownApi;
    } else custom_base == null;

    // Session directory
    const session_dir = try config.sessionDirForCwd(arena, environ, cwd, cli.session_dir);
    var store = try agent.session.Store.open(gpa, io, cwd, session_dir, .{
        .source = cli.session,
        .fork_source = cli.fork,
        .latest = cli.continue_session,
        .persist = !cli.no_session,
    });
    defer store.deinit();
    const sess = &store.session;

    if (cli.name) |n| try sess.setName(n);

    // Context / skills / prompts
    var context_count: usize = 0;
    var skills_count: usize = 0;
    var system_body: []const u8 = agent.default_system_prompt;
    var context_prompt: []const u8 = "";
    var owned_system: ?[]u8 = null;
    defer if (owned_system) |s| gpa.free(s);
    var owned_context: ?[]u8 = null;
    defer if (owned_context) |c| gpa.free(c);

    if (!cli.no_context_files) {
        var bundle = try coding.context.discoverTrusted(gpa, io, cwd, agent_dir, trust_project);
        defer bundle.deinit(gpa);
        context_count = bundle.files.len;
        owned_context = try coding.context.assembleContextPrompt(gpa, bundle.files);
        context_prompt = owned_context.?;

        // packages skills dirs
        var pkg_skill_dirs: []const []const u8 = &.{};
        var pkg_dirs_owned: ?[]const []const u8 = null;
        defer if (pkg_dirs_owned) |dirs| {
            for (dirs) |d| gpa.free(d);
            gpa.free(dirs);
        };
        if (agent_dir) |ad| {
            const pkgs = try coding.packages.list(gpa, io, ad);
            defer {
                for (pkgs) |*p| {
                    var mut = p.*;
                    mut.deinit(gpa);
                }
                gpa.free(pkgs);
            }
            pkg_dirs_owned = try coding.packages.packageSkillDirs(gpa, pkgs);
            pkg_skill_dirs = pkg_dirs_owned.?;
        }

        var skills_summary: []const u8 = "";
        var owned_skills_sum: ?[]u8 = null;
        defer if (owned_skills_sum) |s| gpa.free(s);

        if (!cli.no_skills) {
            var skills_list = try coding.skills.discoverTrusted(gpa, io, cwd, agent_dir, pkg_skill_dirs, trust_project);
            if (cli.skills.items.len > 0) {
                skills_list = try coding.skills.filterByNames(gpa, skills_list, cli.skills.items);
            }
            defer {
                for (skills_list) |*s| {
                    var mut = s.*;
                    mut.deinit(gpa);
                }
                gpa.free(skills_list);
            }
            skills_count = skills_list.len;
            owned_skills_sum = try coding.skills.summarize(gpa, skills_list);
            skills_summary = owned_skills_sum.?;
        }

        // CLI system prompt overrides + optional thinking guidance
        const base = cli.system_prompt orelse bundle.system_override orelse agent.default_system_prompt;
        owned_system = try coding.system_prompt.assemble(gpa, .{
            .base_prompt = base,
            .system_override = if (cli.system_prompt != null) cli.system_prompt else bundle.system_override,
            .append_system = bundle.append_system,
            .context_prompt = "", // context passed separately to agent as context_prompt
            .skills_summary = skills_summary,
            .extra_appends = cli.append_system_prompt.items,
            .thinking_level = cli.thinking,
        });
        system_body = owned_system.?;
    } else if (cli.system_prompt) |sp| {
        if (cli.thinking) |level| {
            owned_system = try std.fmt.allocPrint(gpa, "{s}\n\nThinking level: {s}. Reason carefully at this depth.", .{ sp, level });
            system_body = owned_system.?;
        } else {
            system_body = sp;
        }
    } else if (cli.thinking) |level| {
        owned_system = try std.fmt.allocPrint(gpa, "{s}\n\nThinking level: {s}. Reason carefully at this depth.", .{ agent.default_system_prompt, level });
        system_body = owned_system.?;
    }

    // File args @file into messages
    for (cli.file_args.items) |fp| {
        const data = std.Io.Dir.cwd().readFileAlloc(io, fp, arena, .limited(2 * 1024 * 1024)) catch continue;
        const labeled = try std.fmt.allocPrint(arena, "File {s}:\n{s}", .{ fp, data });
        try cli.messages.append(arena, labeled);
    }

    // Prompt templates
    if (!cli.no_prompt_templates and cli.prompt_templates.items.len > 0) {
        const templates = try coding.prompts.discover(gpa, io, cwd, agent_dir);
        defer {
            for (templates) |*t| {
                var mut = t.*;
                mut.deinit(gpa);
            }
            gpa.free(templates);
        }
        for (cli.prompt_templates.items) |tn| {
            if (coding.prompts.findByName(templates, tn)) |t| {
                const keys = [_][]const u8{ "cwd", "model", "provider" };
                const values = [_][]const u8{ cwd, model orelse "", provider_name orelse "" };
                const expanded = try coding.prompts.expand(arena, t.content, &keys, &values);
                try cli.messages.append(arena, expanded);
            }
        }
    }

    // Tool filter (--no-builtin-tools disables the built-in suite)
    const tool_filter = agent.tools.ToolFilter{
        .allow = cli.tools orelse settings.tools,
        .exclude = cli.exclude_tools,
        .no_tools = cli.no_tools or cli.no_builtin_tools,
        .read_only = cli.read_only,
    };

    const max_turns = settings.max_turns;

    // Model client storage (fields remain live so /model can mutate `.model`)
    var mock_storage: ?ai.mock.MockModel = null;
    defer if (mock_storage) |*m| m.deinit(gpa);
    var openai_storage: ?ai.openai.OpenAIClient = null;
    var anthropic_storage: ?ai.anthropic.AnthropicClient = null;
    var google_storage: ?ai.google.GoogleClient = null;
    var active_model_field: ?*[]const u8 = null;
    var model_display_owned: bool = false;
    defer if (model_display_owned) gpa.free(model.?);

    const client: ai.ModelClient = blk: {
        if (cli.mock_script) |path| {
            const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(4 * 1024 * 1024));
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
            };
            active_model_field = &anthropic_storage.?.model;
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
            };
            active_model_field = &google_storage.?.model;
            break :blk google_storage.?.client();
        } else if (api_key) |key| {
            openai_storage = .{
                .api = if (responses_api) .responses else .chat,
                .gpa = gpa,
                .io = io,
                .api_key = key,
                .base_url = base_url,
                .model = model.?,
            };
            active_model_field = &openai_storage.?.model;
            break :blk openai_storage.?.client();
        } else {
            try tui.render.printLine(io, "error: no model configured. Set OPENAI_API_KEY / ANTHROPIC_API_KEY / GOOGLE_API_KEY or --mock-script.");
            try tui.render.printLine(io, "See `pi --help`.");
            std.process.exit(2);
        }
    };

    // Mutable agent config so /reload can update prompts for subsequent turns
    var agent_cfg = agent.AgentConfig{
        .max_turns = max_turns,
        .system_prompt = system_body,
        .context_prompt = context_prompt,
        .tool_filter = tool_filter,
        .verbose = cli.verbose,
    };

    var live = coding.live_state.LiveState{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .agent_dir = agent_dir,
        .trust_project = trust_project,
        .thinking = cli.thinking,
        .agent_cfg = &agent_cfg,
        .owned_system = &owned_system,
        .owned_context = &owned_context,
        .model_display = &model,
        .active_model = active_model_field,
        .model_display_owned = &model_display_owned,
    };

    // Export only mode
    if (cli.export_path) |ep| {
        if (cli.messages.items.len > 0) {
            // run first then export
            const prompt = try joinMessages(arena, cli.messages.items);
            var result = try agent.run(gpa, io, cwd, client, sess, prompt, agent_cfg, null, null);
            defer result.deinit(gpa);
        }
        try coding.export_html.writeFile(gpa, io, sess, store.path, ep);
        try store.save(io);
        return;
    }

    // RPC mode
    if (cli.mode == .rpc) {
        var server = coding.rpc.Server{
            .live = &live,
            .store = &store,
            .client = client,
            .provider = provider.name(),
        };
        try runRpcMode(gpa, io, &server);
        return;
    }

    // Print / one-shot
    if (cli.print or cli.mode == .json) {
        const prompt = try joinMessages(arena, cli.messages.items);
        if (prompt.len == 0) {
            try tui.render.printLine(io, "error: print mode requires a prompt message");
            std.process.exit(2);
        }

        if (cli.mode == .json) {
            var emitter = coding.modes.JsonEmitter{ .io = io };
            var result = try agent.run(gpa, io, cwd, client, sess, prompt, agent_cfg, coding.modes.JsonEmitter.onEvent, &emitter);
            defer result.deinit(gpa);
            // done event already emitted by agent loop
        } else {
            var emitter = coding.modes.PrintEmitter{ .io = io, .verbose = cli.verbose };
            var result = try agent.run(gpa, io, cwd, client, sess, prompt, agent_cfg, coding.modes.PrintEmitter.onEvent, &emitter);
            defer result.deinit(gpa);
            if (!cli.verbose) try tui.render.printLine(io, result.final_text);
        }

        try store.save(io);
        return;
    }

    // Interactive REPL
    try tui.render.renderHeader(io, config.version, context_count, skills_count);
    try tui.render.printLine(io, "Type a prompt and press Enter. Commands: /help /quit /session");

    const settings_text = try coding.settings.formatSettings(arena, settings);

    if (cli.messages.items.len > 0) {
        const prompt = try joinMessages(arena, cli.messages.items);
        try runOne(gpa, io, cwd, client, sess, prompt, agent_cfg, cli.verbose);
        try store.save(io);
    }

    // --resume lists sessions then continues REPL
    if (cli.resume_session) {
        try tui.render.printLine(io, "Sessions:");
        const sessions = try agent.session.listSessions(gpa, io, session_dir);
        defer {
            for (sessions) |*s| {
                var mut = s.*;
                mut.deinit(gpa);
            }
            gpa.free(sessions);
        }
        for (sessions) |s| {
            const msg = try std.fmt.allocPrint(arena, "  {s}  {s}", .{ s.id, s.path });
            try tui.render.printLine(io, msg);
        }
    }

    var stdin_buf: [4096]u8 = undefined;
    var stdin_reader: Io.File.Reader = .init(.stdin(), io, &stdin_buf);

    while (true) {
        try tui.render.writeAll(io, "> ");
        const line = readLine(&stdin_reader, gpa) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        defer gpa.free(line);
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) continue;

        if (trimmed[0] == '/') {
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
            };
            const sr = try coding.slash.handle(slash_ctx, trimmed);
            switch (sr) {
                .quit => break,
                .handled => {
                    try store.save(io);
                    continue;
                },
                .not_command, .run_prompt => {},
            }
        }

        // agent_cfg is var; by-value copy picks up /reload and /model side effects on prompts.
        try runOne(gpa, io, cwd, client, sess, trimmed, agent_cfg, cli.verbose);
        try store.save(io);
    }

    try store.save(io);
}

fn runOne(
    gpa: std.mem.Allocator,
    io: Io,
    cwd: []const u8,
    client: ai.ModelClient,
    sess: *agent.session.Session,
    prompt: []const u8,
    agent_cfg: agent.AgentConfig,
    verbose: bool,
) !void {
    var emitter = coding.modes.PrintEmitter{ .io = io, .verbose = verbose };
    var result = try agent.run(gpa, io, cwd, client, sess, prompt, agent_cfg, coding.modes.PrintEmitter.onEvent, &emitter);
    defer result.deinit(gpa);
    if (!verbose) try tui.render.printLine(io, result.final_text);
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

fn runPackageCommand(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    arena: std.mem.Allocator,
    cmd: []const u8,
    cmd_args: []const []const u8,
) !void {
    const agent_dir = config.agentDir(arena, environ) catch {
        try tui.render.printLine(io, "error: cannot resolve agent dir (set HOME/USERPROFILE or PI_AGENT_DIR)");
        std.process.exit(2);
    };
    config.ensureDir(io, agent_dir) catch {};
    const cwd = try std.process.currentPathAlloc(io, arena);

    if (std.mem.eql(u8, cmd, "install")) {
        if (cmd_args.len == 0) {
            try tui.render.printLine(io, "usage: pi install path:./local-pkg");
            std.process.exit(2);
        }
        var installed = try coding.packages.install(gpa, io, agent_dir, cmd_args[0], cwd);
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
        if (cmd_args.len == 0) {
            try tui.render.printLine(io, "usage: pi remove <name>");
            std.process.exit(2);
        }
        if (try coding.packages.remove(gpa, io, agent_dir, cmd_args[0])) {
            try tui.render.printLine(io, "Removed.");
        } else {
            try tui.render.printLine(io, "Package not found.");
        }
    }
}

fn listModels(io: Io, query: ?[]const u8) !void {
    for (ai.providers.known_models) |m| {
        if (query) |q| {
            if (std.mem.indexOf(u8, m.id, q) == null and std.mem.indexOf(u8, m.display, q) == null) continue;
        }
        var buf: [256]u8 = undefined;
        const line = try std.fmt.bufPrint(&buf, "{s}/{s}\t{s}", .{ m.provider.name(), m.id, m.display });
        try tui.render.printLine(io, line);
    }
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
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(arena);
    while (true) {
        const n = reader.interface.takeByte() catch |err| switch (err) {
            error.EndOfStream => {
                if (list.items.len == 0) return error.EndOfStream;
                break;
            },
            else => return err,
        };
        if (n == '\n') break;
        if (n == '\r') continue;
        if (list.items.len >= 8 * 1024 * 1024) return error.LineTooLong;
        try list.append(arena, n);
    }
    return try list.toOwnedSlice(arena);
}

test "identity stable" {
    try std.testing.expect(std.mem.indexOf(u8, pi_zig.identity, "pi") != null);
}
