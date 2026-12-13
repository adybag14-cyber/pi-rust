//! Native session facade. No environment lookups, prompt discovery, extension
//! loading or implicit tool permissions. The caller always supplies the client.
const std = @import("std");
const agent = @import("agent/root.zig");
const ai = @import("ai/root.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const ReadTool = enum { read, grep, find, ls };

pub const Options = struct {
    /// Borrowed for the session's lifetime. Its transport is the caller's choice.
    client: ai.ModelClient,
    /// Other option strings are copied. No transcript is saved by default.
    cwd: []const u8 = ".",
    directory: ?[]const u8 = null,
    /// In a persistent directory, resume this exact ID or create it if absent.
    id: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    api: ?[]const u8 = null,
    system: []const u8 = agent.default_system_prompt,
    context: []const u8 = "",
    /// Only opt in for trusted data. Read-only does not sandbox the filesystem.
    tools: []const ReadTool = &.{},
    max_turns: usize = 16,
    stream: bool = true,
    auto_compact: bool = false,
    compaction: agent.budget.Policy = .{},
};

/// The strings in an event are borrowed for the callback only. They can
/// contain user or tool data. Provider-private continuations are not exposed.
pub const Event = struct {
    kind: agent.EventKind,
    text: []const u8,
    entry_id: ?[]const u8,
    tool_name: []const u8,
    tool_call_id: []const u8,
    is_error: bool,
    usage: ?ai.Usage,
    compaction: ?agent.compaction.Result,
};

pub const Listener = struct {
    context: ?*anyopaque = null,
    receive: *const fn (?*anyopaque, Event) void,

    fn dispatch(raw: ?*anyopaque, value: agent.AgentEvent) void {
        const self: *const Listener = @ptrCast(@alignCast(raw.?));
        self.receive(self.context, .{
            .kind = value.kind,
            .text = value.text,
            .entry_id = if (value.entry) |e| e.id else null,
            .tool_call_id = value.id,
            .tool_name = value.name,
            .is_error = value.is_error,
            .usage = if (value.entry) |e| e.usage else null,
            .compaction = value.compacted,
        });
    }
};

fn copied(a: Allocator, text: ?[]const u8) !?[]const u8 {
    return if (text) |v| try a.dupe(u8, v) else null;
}

fn validate(text: []const u8) !void {
    if (text.len > 8 * 1024 * 1024) return error.PromptTooLarge;
    if (std.mem.trim(u8, text, " \r\n\t").len == 0) return error.EmptyPrompt;
    if (std.mem.indexOfScalar(u8, text, 0) != null or !std.unicode.utf8ValidateSlice(text)) return error.BinaryInputNotSupported;
}

pub fn createAgentSession(gpa: Allocator, io: Io, options: Options) !AgentSession {
    if (options.max_turns == 0 or options.max_turns > 10000) return error.InvalidTurnLimit;
    if (options.cwd.len == 0) return error.InvalidWorkingDirectory;
    if (options.directory) |d| if (d.len == 0) return error.InvalidSessionDirectory;
    var owned = std.heap.ArenaAllocator.init(gpa);
    errdefer owned.deinit();
    const a = owned.allocator();
    const cwd = try a.dupe(u8, options.cwd);
    const dir = try a.dupe(u8, options.directory orelse "");
    var store = try agent.session.Store.open(gpa, io, cwd, dir, .{
        .persist = options.directory != null,
        .session_id = options.id,
    });
    errdefer store.deinit();
    const allow = try a.alloc([]const u8, options.tools.len);
    for (options.tools, allow) |tool, *item| item.* = @tagName(tool);
    const config = agent.AgentConfig{
        .system_prompt = try a.dupe(u8, options.system),
        .context_prompt = try a.dupe(u8, options.context),
        .provider = try copied(a, options.provider),
        .api = try copied(a, options.api),
        .model = try copied(a, options.model),
        .stream = options.stream,
        .max_turns = options.max_turns,
        .auto_compact = options.auto_compact,
        .compaction = options.compaction,
        .tool_filter = .{ .allow = allow, .read_only = true },
    };
    return .{
        .gpa = gpa,
        .io = io,
        .memory = owned,
        .cwd = cwd,
        .client = options.client,
        .store = store,
        .config = config,
        .queue = .{ .gpa = gpa, .io = io },
    };
}

/// One owner. Do not copy, move or deinitialize while running. This synchronous
/// facade does not spawn threads. From a listener, use only steer, followUp,
/// abort or pending; do not mutate session fields directly.
pub const AgentSession = struct {
    gpa: Allocator,
    io: Io,
    memory: std.heap.ArenaAllocator,
    cwd: []const u8,
    client: ai.ModelClient,
    config: agent.AgentConfig,
    store: agent.session.Store,
    queue: agent.inbox.Inbox,
    running: bool = false,

    pub fn deinit(self: *AgentSession) void {
        std.debug.assert(!self.running);
        self.queue.deinit();
        self.store.deinit();
        self.memory.deinit();
        self.* = undefined;
    }

    /// The caller owns the returned RunResult; call result.deinit(gpa).
    /// Prompt text is literal. Slash commands and file references are not run.
    pub fn prompt(self: *AgentSession, text: []const u8, listener: ?Listener) !agent.RunResult {
        if (self.running) return error.AgentBusy;
        try validate(text);
        self.running = true;
        defer self.running = false;
        const branch = try self.store.session.branchEntries(self.gpa);
        defer self.gpa.free(branch);
        self.queue.begin(branch.len);
        defer self.queue.finish();
        var config = self.config;
        config.inbox = &self.queue;
        var observer = listener;
        const ctx: ?*anyopaque = if (observer) |*value| value else null;
        return agent.runStored(self.gpa, self.io, self.cwd, self.client, &self.store, text, config, if (listener != null) Listener.dispatch else null, ctx);
    }

    pub fn steer(self: *AgentSession, text: []const u8) !void {
        try validate(text);
        try self.queue.push(.steer, text, true);
    }

    pub fn followUp(self: *AgentSession, text: []const u8) !void {
        try validate(text);
        try self.queue.push(.followUp, text, true);
    }

    pub fn abort(self: *AgentSession) bool {
        return self.queue.abort();
    }

    pub fn pending(self: *AgentSession) usize {
        return self.queue.count();
    }

    pub fn clearQueue(self: *AgentSession) !void {
        if (self.running) return error.AgentBusy;
        var temp = std.heap.ArenaAllocator.init(self.gpa);
        defer temp.deinit();
        _ = try self.queue.snapshot(temp.allocator(), true);
    }

    pub fn contextUsage(self: *AgentSession) !agent.budget.Usage {
        if (self.running) return error.AgentBusy;
        return self.config.contextUsage(self.gpa, &self.store.session);
    }

    /// Stats strings borrow the session through its next mutation.
    pub fn stats(self: *AgentSession) !agent.Session.Stats {
        if (self.running) return error.AgentBusy;
        return self.store.session.stats(self.store.path);
    }

    pub fn label(self: *AgentSession, entry_id: []const u8, name: ?[]const u8) !void {
        if (self.running) return error.AgentBusy;
        try self.store.bookmark(self.io, entry_id, name);
    }

    pub fn selectLeaf(self: *AgentSession, entry_id: []const u8) !void {
        if (self.running) return error.AgentBusy;
        if (self.pending() != 0) return error.PendingMessages;
        try self.store.selectLeaf(self.io, entry_id);
    }

    /// A bounded active-branch exchange, not a complete session backup.
    /// The caller owns the returned bytes and must free them with allocator.
    pub fn exportJsonl(self: *AgentSession, allocator: Allocator) ![]u8 {
        if (self.running) return error.AgentBusy;
        const now: i64 = @intCast(Io.Timestamp.now(self.io, .real).toMilliseconds());
        return @import("coding_agent/pi_archive.zig").render(allocator, &self.store.session, now);
    }

    pub fn exportHtml(self: *AgentSession, allocator: Allocator) ![]u8 {
        if (self.running) return error.AgentBusy;
        return @import("coding_agent/export_html.zig").exportHtml(allocator, &self.store.session);
    }
};

const Probe = struct {
    session: *AgentSession,
    deltas: usize = 0,
    tools_blocked: usize = 0,
    injected: bool = false,
    failed: bool = false,
    cancel: bool = false,

    fn receive(ctx: ?*anyopaque, value: Event) void {
        const self: *Probe = @ptrCast(@alignCast(ctx.?));
        if (value.kind == .text_delta) {
            self.deltas += 1;
            if (self.cancel and !self.session.abort()) self.failed = true;
        }
        if (value.kind == .tool_result and value.is_error) self.tools_blocked += 1;
        if (value.kind == .user and !self.cancel and !self.injected) {
            self.injected = true;
            self.session.followUp("last") catch {
                self.failed = true;
            };
            self.session.steer("first") catch {
                self.failed = true;
            };
            if (self.session.pending() != 2) self.failed = true;
            if (self.session.prompt("re-enter", null)) |result| {
                var unexpected = result;
                unexpected.deinit(self.session.gpa);
                self.failed = true;
            } else |err| if (err != error.AgentBusy) {
                self.failed = true;
            }
        }
    }
};

test "embedded session streams, drains steering before follow-ups and rejects unadvertised tools" {
    const gpa = std.testing.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(gpa,
        \\[{"expect":{"tools":[],"last_contains":"/help @not-a-file"},
        \\  "tool_calls":[{"id":"a","name":"write","arguments":{}}]},
        \\ {"chunks":["ok","!"],"expect":{"roles":["assistant","tool","user"],"last_contains":"first"}},
        \\ {"content":"done","usage":{"input":40,"output":1},"expect":{"last_contains":"last"}}]
    );
    defer mock.deinit(gpa);
    var session = try createAgentSession(gpa, std.testing.io, .{ .client = mock.client() });
    defer session.deinit();
    try std.testing.expectError(error.EmptyPrompt, session.prompt("\n", null));
    try std.testing.expectError(error.BinaryInputNotSupported, session.prompt("a\x00b", null));
    try std.testing.expectError(error.TurnAlreadyFinished, session.steer("late"));
    var probe = Probe{ .session = &session };
    var result = try session.prompt("/help @not-a-file", .{ .context = &probe, .receive = Probe.receive });
    defer result.deinit(gpa);
    try std.testing.expect(!probe.failed and probe.injected);
    try std.testing.expect(probe.deltas >= 3);
    try std.testing.expectEqual(1, probe.tools_blocked);
    try std.testing.expectEqual(3, result.turns);
    try std.testing.expectEqualStrings("done", result.final_text);
    try std.testing.expectEqual(41, (try session.contextUsage()).tokens);
    const stats = try session.stats();
    try std.testing.expectEqual(7, stats.totalMessages);
    try std.testing.expect(stats.sessionFile == null);
    try session.label("m1", "bookmark");
    try session.selectLeaf("m1");
    const json = try session.exportJsonl(gpa);
    defer gpa.free(json);
    const html = try session.exportHtml(gpa);
    defer gpa.free(html);
    try std.testing.expect(std.mem.indexOf(u8, json, "bookmark") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "bookmark") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "done") == null);
    try session.clearQueue();
}

test "embedded session can abort a delta, recover and reopen a named directory" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var mock = try ai.mock.MockModel.loadFromJson(gpa,
        \\[{"chunks":["one","two"]},
        \\ {"content":"recovered","expect":{"roles":["system","user"],"tools":["ls"]}},
        \\ {"content":"resumed","expect":{"roles":["system","user","assistant","user"]}}]
    );
    defer mock.deinit(gpa);
    const opts = Options{ .client = mock.client(), .directory = dir, .id = "example", .tools = &.{.ls} };
    {
        var session = try createAgentSession(gpa, io, opts);
        defer session.deinit();
        var probe = Probe{ .session = &session, .cancel = true };
        try std.testing.expectError(error.Aborted, session.prompt("interrupted", .{ .context = &probe, .receive = Probe.receive }));
        try std.testing.expectEqual(1, probe.deltas);
        try std.testing.expectEqual(0, (try session.stats()).totalMessages);
        var result = try session.prompt("second", null);
        defer result.deinit(gpa);
        try std.testing.expectEqualStrings("recovered", result.final_text);
    }
    var session = try createAgentSession(gpa, io, opts);
    defer session.deinit();
    var result = try session.prompt("third", null);
    defer result.deinit(gpa);
    try std.testing.expectEqualStrings("resumed", result.final_text);
    try std.testing.expectEqual(4, (try session.stats()).totalMessages);
}
