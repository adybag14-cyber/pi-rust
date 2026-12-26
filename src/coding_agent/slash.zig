//! Builtin slash command handlers for interactive REPL.
const std = @import("std");
const Io = std.Io;
const session_mod = @import("../agent/session.zig");
const compaction = @import("../agent/compaction.zig");
const export_html = @import("export_html.zig");
const settings_mod = @import("settings.zig");
const context_mod = @import("context.zig");
const skills_mod = @import("skills.zig");
const theme = @import("../tui/theme.zig");
const tui_render = @import("../tui/render.zig");
const live_state = @import("live_state.zig");

fn modelAliasSelector(line: []const u8) ?[]const u8 {
    const space = @import("../agent/command_space.zig");
    const command = "/model";
    if (!std.mem.startsWith(u8, line, command)) return null;
    const args = line[command.len..];
    if (space.width(args) == 0) return null;
    const trimmed = space.trim(args);
    const flag = "--alias";
    if (!std.mem.startsWith(u8, trimmed, flag)) return null;
    const value = trimmed[flag.len..];
    if (value.len == 0 or value[0] == '=') return "";
    if (space.width(value) == 0) return null;
    if (args[0] != ' ' or value[0] != ' ') return "";
    return std.mem.trim(u8, value, " ");
}

test "model alias selector claims malformed reserved syntax without activating it" {
    const t = std.testing;
    try t.expectEqualStrings("quick", modelAliasSelector("/model --alias quick").?);
    try t.expectEqualStrings("quick", modelAliasSelector("/model  --alias   quick").?);
    for ([_][]const u8{ "/model --alias", "/model --alias=quick", "/model\t--alias quick", "/model --alias\tquick", "/model\u{a0}--alias quick" }) |line| {
        try t.expectEqualStrings("", modelAliasSelector(line).?);
    }
    for ([_][]const u8{ "/model", "/model quick", "/models --alias quick", "/model --alias-other" }) |line| {
        try t.expect(modelAliasSelector(line) == null);
    }
}

pub const LiveState = live_state.LiveState;

pub const SlashResult = enum {
    handled,
    // Only a completed session replacement or a selected branch, not
    // help, cancellation, a missing target or a failed save.
    navigated,
    quit,
    not_command,
    run_prompt,
};

pub const SlashContext = struct {
    gpa: std.mem.Allocator,
    io: Io,
    cwd: []const u8,
    sess: *session_mod.Session,
    store: ?*session_mod.Store = null,
    session_dir: ?[]const u8,
    agent_dir: ?[]const u8,
    model: *?[]const u8,
    provider: *?[]const u8,
    settings_text: []const u8,
    trust_project: bool = true,
    /// When set, /model and /reload mutate live agent/client state for subsequent turns.
    live: ?*live_state.LiveState = null,
    themes: ?*theme.Snapshot = null,
    local_presentation: ?*@import("settings.zig").LocalPresentation = null,
    owner_palette_auto_rgb: ?bool = null,
    // Resolved by the REPL from its current collected presentation settings.
    pad_collected_reports: bool = false,
    mcp_disabled: bool = false,
    bindings: ?*@import("../tui/keys.zig").Bindings = null,
    transcript_scrollbar: @import("../tui/picker.zig").Scrollbar = .auto,
    transcript_wheel: ?@import("../tui/wheel.zig").Preference = null,
    transcript_wheel_accelerate: bool = true,
    collapse_changelog: bool = false,
    terminal_clipboard: bool = false,
    // Admitted by the launcher only; this is not permission to reveal data.
    local_fullscreen: bool = false,
    // The same direct launcher also owns the current alternate buffer.
    local_transcript_viewport: bool = false,
    // Optional, explicitly injected synchronous host callback. The normal
    // launcher does not bind a live model or grant context disclosure here.
    branch_summary_provider: ?@import("branch_preview.zig").SummaryProvider = null,
    // Explicit per-confirmation injection only. A factory is never opened
    // merely by offering the menu, and failure cannot fall back to a client.
    branch_summary_factory: ?@import("../agent/summary_attempt.zig").Factory = null,
    // The input owner increments generation on any conversation replacement,
    // even an exact round trip. No activation from a settings file.
    branch_summary_confirmation: ?@import("tree_consent.zig").Host = null,
    // Launcher-owned ordinary fullscreen tree only; never park a chooser
    // or infer permission from a redirected or fixture reader.
    owned_tree_escape_timeout_ms: ?u16 = null,
    local_compaction_notice: bool = false,
    program_status: ?@import("../tui/capabilities.zig").ProgramStatus = null,
    keybindings_source: @import("../tui/keys.zig").Source = .none,

    /// For completed, app-formatted reports only, not transcript text or status.
    pub fn printCollectedReport(self: SlashContext, text: []const u8) !void {
        const pad = self.local_fullscreen and self.local_presentation != null and self.pad_collected_reports;
        return tui_render.printCollectedReport(self.io, text, pad);
    }
};

pub fn requestTerminalCopy(ctx: SlashContext, text: []const u8) !void {
    const sent = ctx.terminal_clipboard and !@import("../tui/input.zig").containsLogin(text) and
        (try @import("../tui/clipboard.zig").send(ctx.gpa, ctx.io, text));
    try tui_render.printLine(ctx.io, if (sent)
        "Clipboard request sent to this terminal."
    else
        "No eligible plain text copied.");
}

fn assistantTerminalCopyText(sess: *const session_mod.Session) ?[]const u8 {
    const space = @import("../agent/command_space.zig");
    const clipboard = @import("../tui/clipboard.zig");
    const transcript = @import("../agent/transcript.zig");

    // Select once using the legacy displayed-text rule. A rejected authored
    // view of the selected row must not substitute another answer.
    var current = sess.lastEntryId();
    while (current) |id| {
        const row = sess.entry(id) orelse return null;
        if (row.stopReason()) |reason| {
            const displayed = space.trim(row.content);
            if (displayed.len > 0) {
                const authored = row.projected_assistant_rpc_text orelse return displayed;
                if (authored.len > row.content.len or !clipboard.eligibleText(displayed)) return "";
                var authored_view = row.*;
                authored_view.content = authored;
                if (transcript.hidden(row) != null or transcript.hidden(&authored_view) != null) return "";

                const text = space.trim(authored);
                if (!clipboard.eligibleText(text)) return "";

                var display_view = row.*;
                display_view.content = displayed;
                authored_view.content = text;
                if (transcript.hidden(&display_view) != null or transcript.hidden(&authored_view) != null) return "";
                return text;
            }
            if (reason == .stop and !row.is_error) return null;
        }
        current = row.parent_id;
    }
    return null;
}

pub const TreeReviewCommand = struct {
    kind: Kind,
    target: ?[]const u8,

    pub const Kind = enum { preview, summary };
};

/// Claim the whole reserved name even with a template-style separator.
/// Only the native ASCII-space delimiter can grant a review action.
pub fn treeReviewCommand(line: []const u8) ?TreeReviewCommand {
    const names = [_]struct { []const u8, TreeReviewCommand.Kind }{
        .{ "/tree-preview", .preview },
        .{ "/tree-summary", .summary },
    };
    for (names) |spec| {
        if (!std.mem.startsWith(u8, line, spec[0])) continue;
        const rest = line[spec[0].len..];
        if (rest.len != 0 and @import("../agent/command_space.zig").width(rest) == 0) continue;
        if (rest.len == 0 or rest[0] != ' ') return .{ .kind = spec[1], .target = null };
        const arg = std.mem.trim(u8, rest[1..], " \t");
        return .{ .kind = spec[1], .target = if (arg.len == 0) null else arg };
    }
    return null;
}

pub fn reportTreeReviewError(io: Io, problem: anyerror) !void {
    switch (problem) {
        error.UnknownEntry => try tui_render.printLine(io, "Unknown entry. Use /tree to list entry IDs."),
        error.InvalidPreviewTarget => try tui_render.printLine(io, "Invalid branch preview entry ID. Nothing changed."),
        error.BranchPreviewLimit => try tui_render.printLine(io, "Branch preview is too deep. Nothing changed."),
        error.InvalidSession => try tui_render.printLine(io, "The local branch cannot be reviewed. Nothing changed."),
        else => return problem,
    }
}

pub fn showTreePreview(ctx: SlashContext, target: ?[]const u8) !void {
    const id = target orelse {
        try tui_render.printLine(ctx.io, "Usage: /tree-preview <entry-id>");
        return;
    };
    const result = @import("branch_preview.zig").preview(ctx.sess, id) catch |err| return reportTreeReviewError(ctx.io, err);
    var buf: [192]u8 = undefined;
    const output = try std.fmt.bufPrint(&buf, "Branch preview: {s}; retain {d}, leave {d}, enter {d}. Nothing changed.", .{
        result.relation.label(), result.retained, result.leaving, result.entering,
    });
    try ctx.printCollectedReport(output);
}

test "reserved tree review names claim malformed separators without granting actions" {
    const t = std.testing;
    try t.expect(treeReviewCommand("/tree m3") == null);
    try t.expect(treeReviewCommand("/tree-preview-other m3") == null);
    try t.expect(treeReviewCommand("/tree-summary-skill") == null);
    for ([_][]const u8{ "/tree-preview", "/tree-preview\tm3", "/tree-preview\u{a0}m3" }) |line| {
        const claimed = treeReviewCommand(line).?;
        try t.expectEqual(.preview, claimed.kind);
        try t.expect(claimed.target == null);
    }
    for ([_][]const u8{ "/tree-summary", "/tree-summary\tm3", "/tree-summary\u{3000}m3" }) |line| {
        const claimed = treeReviewCommand(line).?;
        try t.expectEqual(.summary, claimed.kind);
        try t.expect(claimed.target == null);
    }
    try t.expectEqualStrings("m3", treeReviewCommand("/tree-preview m3").?.target.?);
    try t.expectEqualStrings("m4", treeReviewCommand("/tree-summary  m4\t").?.target.?);
}

const UsageEvidenceIntent = enum { show, show_active, syntax_only };

/// Claim only the new subcommand, including separator variations which
/// must be refused locally rather than falling through to a model.
fn usageEvidenceIntent(line: []const u8) ?UsageEvidenceIntent {
    const prefix = "/session";
    const keyword = "usage";
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    const ws = @import("../agent/command_space.zig");
    const rest = line[prefix.len..];
    if (ws.width(rest) == 0) return null;
    var start: usize = 0;
    var native_space = true;
    while (start < rest.len) {
        const width = ws.width(rest[start..]);
        if (width == 0) break;
        if (width != 1 or rest[start] != ' ') native_space = false;
        start += width;
    }
    if (!std.mem.startsWith(u8, rest[start..], keyword)) return null;
    const ends = rest[start + keyword.len ..];
    if (ends.len != 0 and ws.width(ends) == 0 and ends[0] != '=') return null;
    if (!native_space) return .syntax_only;
    const option = std.mem.trim(u8, ends, " ");
    if (option.len == 0) return .show;
    return if (std.mem.eql(u8, option, "active")) .show_active else .syntax_only;
}

fn showUsageEvidence(ctx: SlashContext, active_only: bool) !void {
    const evidence = (if (active_only) ctx.sess.activeUsageEvidence() else ctx.sess.usageEvidence()) catch |err| switch (err) {
        error.UsageEvidenceTooManyEntries => return tui_render.printLine(ctx.io, "Usage evidence unavailable: too many stored entries."),
        error.UsageEvidenceOverflow => return tui_render.printLine(ctx.io, "Usage evidence unavailable: a numeric total overflowed."),
        error.InvalidSession => return tui_render.printLine(ctx.io, "Active branch usage evidence unavailable: invalid session ancestry."),
    };
    const Metric = @import("../agent/usage_evidence.zig").Metric;
    const fields = [_]struct { []const u8, Metric }{
        .{ "input", evidence.input },
        .{ "output", evidence.output },
        .{ "cache read", evidence.cache_read },
        .{ "cache write", evidence.cache_write },
        .{ "reasoning subset", evidence.reasoning },
        .{ "image output subset", evidence.image_output },
        .{ "one-hour cache write subset", evidence.cache_write_1h },
    };
    var storage: [1536]u8 = undefined;
    var writer = Io.Writer.fixed(&storage);
    const heading: []const u8 = if (active_only) "Active branch" else "Stored";
    try writer.print("{s} usage evidence: {d}/{d} eligible rows report usage. Not a bill or a context estimate.", .{
        heading, evidence.usage_entries, evidence.eligible_entries,
    });
    for (fields) |field| {
        try writer.print("\n{s}: ", .{field[0]});
        const report = field[1];
        if (report.subtotal.tokens) |value| {
            try writer.print("{d} observed tokens", .{value});
        } else {
            try writer.writeAll("unavailable");
        }
        try writer.print(" ({d}/{d} observed; {d} ambiguous zeros; {d} invalid subsets)", .{
            report.observed_entries, evidence.eligible_entries, report.ambiguous_zero_entries, report.invalid_subset_entries,
        });
    }
    try ctx.printCollectedReport(writer.buffered());
}

test "usage evidence command claims only its native option and treats alternate delimiters as inert" {
    const t = std.testing;
    for ([_][]const u8{ "/session", "/session browse", "/session search", "/session usage-tool", "/sessionx usage" }) |line|
        try t.expect(usageEvidenceIntent(line) == null);
    for ([_][]const u8{ "/session usage", "/session  usage " }) |line|
        try t.expectEqual(UsageEvidenceIntent.show, usageEvidenceIntent(line).?);
    for ([_][]const u8{ "/session usage active", "/session  usage  active " }) |line|
        try t.expectEqual(UsageEvidenceIntent.show_active, usageEvidenceIntent(line).?);
    for ([_][]const u8{
        "/session\tusage",
        "/session\u{a0}usage",
        "/session usage=remote",
        "/session usage extra",
        "/session usage\t",
        "/session usage\tactive",
        "/session usage\u{a0}active",
        "/session usage=active",
        "/session usage active=extra",
        "/session usage active extra",
        "/session usage ACTIVE",
    }) |line| try t.expectEqual(UsageEvidenceIntent.syntax_only, usageEvidenceIntent(line).?);
}

const CompactPreviewIntent = union(enum) {
    focus: []const u8,
    syntax_only,
};

fn compactPreviewIntent(line: []const u8) ?CompactPreviewIntent {
    const prefix = "/session";
    const keyword = "compact-preview";
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    const ws = @import("../agent/command_space.zig");
    const rest = line[prefix.len..];
    var start: usize = 0;
    var native = true;
    while (start < rest.len) {
        const width = ws.width(rest[start..]);
        if (width == 0) break;
        if (rest[start] != ' ') native = false;
        start += width;
    }
    if (start == 0 or !std.mem.startsWith(u8, rest[start..], keyword)) return null;
    const argument = rest[start + keyword.len ..];
    if (argument.len == 0) return if (native) .{ .focus = "" } else .syntax_only;
    if (ws.width(argument) == 0 and argument[0] != '=') return null;
    if (!native or argument[0] != ' ') return .syntax_only;
    return .{ .focus = std.mem.trim(u8, argument, " \t") };
}

fn showCompactPreview(ctx: SlashContext, focus: []const u8) !void {
    const result = compaction.preview(ctx.sess, .{ .focus = focus }) catch |err| switch (err) {
        error.InvalidCompactionFocus => return tui_render.printLine(ctx.io, "Invalid compaction focus. Nothing changed."),
        error.InvalidSession => return tui_render.printLine(ctx.io, "Invalid session ancestry. Nothing changed."),
        else => return err,
    };
    const plan = result orelse return tui_render.printLine(ctx.io, "Compaction preview: no safe change needed. Nothing changed.");
    var buf: [256]u8 = undefined;
    const out = try std.fmt.bufPrint(&buf, "Compaction preview: would replace {d} older active-path entries with a {d}-byte local summary and keep {d} recent entries. Nothing changed.", .{
        plan.replaced, plan.summary_bytes, plan.retained,
    });
    try ctx.printCollectedReport(out);
}

/// True means a local observer handled the whole command; the launcher
/// must not persist a session or send a model prompt for this result.
pub fn handleReadOnly(ctx: SlashContext, line: []const u8) !bool {
    if (std.mem.eql(u8, line, "/name")) {
        const title = ctx.sess.name;
        if (session_mod.validLabel(title)) {
            var buf: [320]u8 = undefined;
            try tui_render.printLine(ctx.io, try std.fmt.bufPrint(&buf, "Session name: {s}", .{title}));
        } else {
            try tui_render.printLine(ctx.io, "usage: /name <session-name>");
        }
        return true;
    }
    if (compactPreviewIntent(line)) |plan| {
        switch (plan) {
            .focus => |focus| try showCompactPreview(ctx, focus),
            .syntax_only => try tui_render.printLine(ctx.io, "Usage: /session compact-preview [focus terms]"),
        }
        return true;
    }
    const intent = usageEvidenceIntent(line) orelse return false;
    switch (intent) {
        .show => try showUsageEvidence(ctx, false),
        .show_active => try showUsageEvidence(ctx, true),
        .syntax_only => try tui_render.printLine(ctx.io, "Usage: /session usage"),
    }
    return true;
}

/// Keep ordinary paths literal, including existing unquoted space spellings.
/// A leading quote must delimit the whole path; malformed syntax never
/// falls back to the default destination.
fn exportPathArgument(arg: []const u8) !?[]const u8 {
    if (arg.len == 0) return null;
    const path = if (arg[0] == '"' or arg[0] == '\'') blk: {
        const close = std.mem.indexOfScalarPos(u8, arg, 1, arg[0]) orelse return error.InvalidExportPath;
        if (std.mem.trim(u8, arg[close + 1 ..], " \t").len != 0) return error.InvalidExportPath;
        break :blk arg[1..close];
    } else arg;
    if (path.len == 0 or path.len >= Io.Dir.max_path_bytes or !export_html.isPrintablePath(path)) return error.InvalidExportPath;
    return path;
}

test "local export consumes one literal path and refuses ambiguous syntax" {
    const t = std.testing;
    try t.expect((try exportPathArgument("")) == null);
    try t.expectEqualStrings("old space.html", (try exportPathArgument("old space.html")).?);
    try t.expectEqualStrings("with spaces.jsonl", (try exportPathArgument("\"with spaces.jsonl\"")).?);
    try t.expectEqualStrings("résumé.html", (try exportPathArgument("'résumé.html'")).?);
    try t.expectEqualStrings("neither~nor*.html", (try exportPathArgument("neither~nor*.html")).?);
    for ([_][]const u8{ "\"\"", "\"bad.html", "'bad.html' extra", "unsafe\x1b.html", "unsafe\u{009b}.html", "unsafe\xff.html" }) |raw| {
        try t.expectError(error.InvalidExportPath, exportPathArgument(raw));
    }
}

pub fn handle(ctx: SlashContext, line: []const u8) !SlashResult {
    return handleImpl(ctx, line, null);
}

pub fn handleWithNativeResumeOrigin(ctx: SlashContext, line: []const u8, native_origin: *bool) !SlashResult {
    native_origin.* = false;
    return handleImpl(ctx, line, native_origin);
}

fn handleImpl(ctx: SlashContext, line: []const u8, native_origin: ?*bool) !SlashResult {
    if (line.len == 0 or line[0] != '/') return .not_command;

    if (treeReviewCommand(line)) |review| {
        // Plain or redirected mode cannot display a summary or enter a
        // support path that might send the reserved command to a model.
        if (review.kind == .summary) return error.TreeSummaryRequiresLocalFullscreen;
        // The plain dispatcher saves handled commands; never let a preview
        // initiate a pending write. A clean Store.save is a no-op.
        if (ctx.store) |store| {
            if (store.path != null and store.session.dirty) return error.BranchPreviewRequiresCleanSession;
        }
        try showTreePreview(ctx, review.target);
        return .handled;
    }

    const rest = line[1..];
    const space = std.mem.indexOfScalar(u8, rest, ' ');
    const cmd = if (space) |s| rest[0..s] else rest;
    const arg = if (space) |s| std.mem.trim(u8, rest[s + 1 ..], " \t") else "";

    if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "?")) {
        try tui_render.printLine(ctx.io,
            \\Slash commands:
            \\  /help /quit /exit /session [models|history|browse|usage] /new /name <n> /model <id> /models /scoped-models [patterns|*|reset] /cycle-model [previous]
            \\  /context /compact [focus terms] /export [path] /export-jsonl <path> /fork [entry-id] /clone [--all-branches]
            \\  /backup <new.jsonl> /import <path> /import-copy <path> /attach [add|send|clear]
            \\  /commands /skill:<name> [args] /<template> [args] /thinking [level|next] /tool-output [on|off]
            \\  /tree [entry-id] /label <entry-id> <name|-> /labels /mcp /paste /theme [name] /reload /hotkeys /changelog /copy
            \\  /tree-preview <entry-id> /tree-summary <entry-id> (local fullscreen choice for text)
            \\  /login <provider> <key> /logout [provider] /settings /trust /resume [id-or-path]
            \\  /session compact-preview [focus terms] (read-only local plan)
            \\  /session browse-wrap (local fullscreen; Alt+Up/Down scroll the selected excerpt)
        );
        return .handled;
    }
    if (std.mem.eql(u8, cmd, "quit") or std.mem.eql(u8, cmd, "exit")) {
        return .quit;
    }
    if (std.mem.eql(u8, cmd, "attach")) {
        try tui_render.printLine(ctx.io, "Attachments require a direct local fullscreen terminal.");
        return .handled;
    }
    if (std.mem.eql(u8, cmd, "mcp")) {
        if (ctx.mcp_disabled) return error.McpDisabled;
        if (arg.len != 0) return error.InvalidMcpArguments;
        try @import("mcp.zig").run(ctx.gpa, ctx.io, ctx.agent_dir, &.{"list"}, true);
        return .handled;
    }
    if (std.mem.eql(u8, cmd, "theme")) {
        const palette_state = ctx.themes orelse return error.NoThemeRegistry;
        const themes = &palette_state.registry;
        if (arg.len != 0) {
            try themes.select(arg);
            palette_state.cli_selection = null;
            tui_render.setPalette(themes.get());
        }
        for (themes.items.items, 0..) |item, i| {
            if (arg.len != 0 and i != themes.active) continue;
            try tui_render.writeAll(ctx.io, if (i == themes.active) "* " else "  ");
            try tui_render.printLine(ctx.io, item.name);
        }
        return .handled;
    }
    if (std.mem.eql(u8, cmd, "session")) {
        if (std.mem.eql(u8, arg, "browse") or std.mem.eql(u8, arg, "browse-wrap")) {
            try tui_render.printLine(ctx.io, "Transcript browser needs a fullscreen terminal. Use /session history here.");
            return .handled;
        }
        if (std.mem.eql(u8, arg, "history")) {
            try tui_render.transcript(ctx.io, ctx.gpa, ctx.sess, false);
            return .handled;
        }
        if (std.mem.eql(u8, arg, "models")) {
            var report = try ctx.sess.modelStats(ctx.gpa);
            defer report.deinit();
            try tui_render.modelUsage(ctx.io, report);
            return .handled;
        }
        const path = if (ctx.store) |store| store.path else null;
        const stats = if (ctx.live) |live| try live.agent_cfg.sessionStats(ctx.gpa, ctx.sess, path) else try ctx.sess.stats(path);
        var cost_buf: [80]u8 = undefined;
        const cost = if (stats.cost == .float) std.fmt.bufPrint(&cost_buf, "{d}", .{stats.cost.float}) catch "out of range" else "unknown";
        const msg = try std.fmt.allocPrint(ctx.gpa, "session id={s} name={s} messages={d} tip={s}\n" ++
            "active context={d}  user={d} assistant={d}  tool calls={d} results={d}\n" ++
            "tokens={d} (input={d} output={d} cache read={d} write={d}; usage reported={d}/{d})  cost={s} ({s})", .{ stats.sessionId, if (ctx.sess.name.len > 0) ctx.sess.name else "(unnamed)", stats.totalMessages, ctx.sess.lastEntryId() orelse "none", stats.activeContextEntries, stats.userMessages, stats.assistantMessages, stats.toolCalls, stats.toolResults, stats.tokens.total, stats.tokens.input, stats.tokens.output, stats.tokens.cacheRead, stats.tokens.cacheWrite, stats.usageRecords, stats.assistantMessages, cost, @tagName(stats.costBasis) });
        defer ctx.gpa.free(msg);
        try tui_render.printLine(ctx.io, msg);
        if (stats.toolUsageRecords != 0) {
            var buf: [96]u8 = undefined;
            try tui_render.printLine(ctx.io, try std.fmt.bufPrint(&buf, "Tool result usage records included: {d}", .{stats.toolUsageRecords}));
        }
        if (stats.contextUsage) |usage| {
            var buf: [180]u8 = undefined;
            const line_out = if (usage.tokens) |n|
                try std.fmt.bufPrint(&buf, "Context estimate: {d} / {d} tokens ({d:.1}%)", .{ n, usage.contextWindow, usage.percent.? })
            else
                try std.fmt.bufPrint(&buf, "Context: awaiting fresh usage after projection (window {d}); /context for a local estimate.", .{usage.contextWindow});
            try tui_render.printLine(ctx.io, line_out);
        }
        return .handled;
    }
    if (std.mem.eql(u8, cmd, "new")) {
        const store = ctx.store orelse return error.NoSessionStore;
        try store.switchTo(ctx.io, .{ .fresh = ctx.cwd });
        try tui_render.printLine(ctx.io, "Started new session.");
        return .navigated;
    }
    if (std.mem.eql(u8, cmd, "name")) {
        if (arg.len == 0) {
            try tui_render.printLine(ctx.io, "usage: /name <session-name>");
            return .handled;
        }
        const title = try session_mod.displayName(arg, false);
        if (ctx.store) |store| try store.rename(ctx.io, title) else try ctx.sess.setName(title);
        try tui_render.printLine(ctx.io, "Session named.");
        return .handled;
    }
    if (std.mem.eql(u8, cmd, "models") or std.mem.eql(u8, cmd, "scoped-models")) {
        const live = ctx.live orelse return error.NoModelState;
        if (std.mem.eql(u8, cmd, "scoped-models") and arg.len != 0) try live_state.setScope(live, arg);
        for (live.choices) |entry| {
            var buf: [380]u8 = undefined;
            const label = try std.fmt.bufPrint(&buf, "{s} {s}/{s}{s}{s}", .{
                if (std.mem.eql(u8, ctx.model.* orelse "", entry.model.id)) "*" else " ",
                entry.model.provider,
                entry.model.id,
                if (entry.thinking != null) ":" else "",
                entry.thinking orelse "",
            });
            try tui_render.printLine(ctx.io, label);
        }
        return .handled;
    }
    if (std.mem.eql(u8, cmd, "cycle-model")) {
        const live = ctx.live orelse return error.NoModelState;
        const previous = std.mem.eql(u8, arg, "previous");
        if (arg.len != 0 and !previous and !std.mem.eql(u8, arg, "next")) return error.InvalidCycleDirection;
        if (try live_state.cycleModel(live, previous)) |target| {
            try tui_render.printLine(ctx.io, target.id);
        } else try tui_render.printLine(ctx.io, "No alternate model in scope.");
        return .handled;
    }
    if (modelAliasSelector(line)) |name| {
        if (name.len == 0) return error.ModelAliasRequiresExplicitName;
        const live = ctx.live orelse return error.ModelAliasNotRegistered;
        const selected = try live_state.applyModelAlias(live, name);
        var buf: [352]u8 = undefined;
        try tui_render.printLine(ctx.io, try std.fmt.bufPrint(&buf, "Selected alias {s} -> openai/{s}.", .{ selected.name, selected.physical_model }));
        return .handled;
    }
    if (std.mem.eql(u8, cmd, "model")) {
        if (arg.len == 0) {
            const m = ctx.model.* orelse "(default)";
            const msg = try std.fmt.allocPrint(ctx.gpa, "model={s}", .{m});
            defer ctx.gpa.free(msg);
            try tui_render.printLine(ctx.io, msg);
            return .handled;
        }
        if (ctx.live) |live| {
            try live_state.applyModel(live, arg);
        } else {
            // Fallback when no live client is wired (should not happen in main REPL).
            ctx.model.* = try ctx.gpa.dupe(u8, arg);
        }
        try tui_render.printLine(ctx.io, "Model updated for subsequent turns.");
        return .handled;
    }
    if (std.mem.eql(u8, cmd, "context")) {
        const live = ctx.live orelse return error.LiveStateUnavailable;
        const usage = try live.agent_cfg.contextUsage(ctx.gpa, ctx.sess);
        const line_out = try std.fmt.allocPrint(ctx.gpa, "Context estimate: {d} tokens ({s}, {d} active messages), window={?d}, threshold={?d}, auto_compact={}", .{
            usage.tokens, @tagName(usage.method), usage.activeMessages, usage.contextWindow, usage.threshold, live.agent_cfg.auto_compact,
        });
        defer ctx.gpa.free(line_out);
        try tui_render.printLine(ctx.io, line_out);
        return .handled;
    }
    if (std.mem.eql(u8, cmd, "compact")) {
        const before = ctx.sess.entries.items.len;
        const changed = compact: {
            const reporter = ctx.program_status;
            if (reporter) |status| status.report(.working);
            errdefer if (reporter) |status| status.report(.failed);
            if (ctx.store) |store| {
                _ = try compaction.compactStored(store, ctx.io, .{ .focus = arg }, 0);
            } else try compaction.compact(ctx.sess, .{ .focus = arg });
            const did_change = ctx.sess.entries.items.len != before;
            if (reporter) |status| status.report(if (did_change) .done else .idle);
            break :compact did_change;
        };
        try tui_render.printLine(ctx.io, if (!changed) "No safe compaction needed." else if (arg.len == 0) "Session compacted." else "Session compacted with local keyword focus.");
        if (changed and ctx.local_compaction_notice) try tui_render.printLine(ctx.io, @import("notices.zig").compaction_note);
        return .handled;
    }
    const export_jsonl = std.mem.eql(u8, cmd, "export-jsonl");
    if (export_jsonl or std.mem.eql(u8, cmd, "export")) {
        const requested = try exportPathArgument(arg);
        if (export_jsonl or (requested != null and std.ascii.endsWithIgnoreCase(requested.?, ".jsonl"))) {
            const target = requested orelse return error.MissingOutputPath;
            try @import("pi_archive.zig").writeFile(ctx.gpa, ctx.io, ctx.sess, target);
            try tui_render.printLine(ctx.io, "Exported active branch in Pi v3 format.");
            return .handled;
        }
        const path = export_html.writeCurrentFile(ctx.gpa, ctx.io, ctx.sess, ctx.store, requested) catch |err| {
            try tui_render.printLine(ctx.io, @errorName(err));
            return .handled;
        };
        defer ctx.gpa.free(path);
        const msg = try std.fmt.allocPrint(ctx.gpa, "Exported to {s}", .{path});
        defer ctx.gpa.free(msg);
        try tui_render.printLine(ctx.io, msg);
        return .handled;
    }
    if (std.mem.eql(u8, cmd, "backup")) {
        if (arg.len == 0) return error.MissingOutputPath;
        try ctx.sess.backup(ctx.io, arg);
        try tui_render.printLine(ctx.io, "Saved native session backup with all branches.");
        return .handled;
    }
    if (std.mem.eql(u8, cmd, "import") or std.mem.eql(u8, cmd, "import-copy")) {
        if (arg.len == 0) {
            try tui_render.printLine(ctx.io, "usage: /import <session.jsonl> or /import-copy <session.jsonl> for a fresh ID");
            return .handled;
        }
        const store = ctx.store orelse return error.NoSessionStore;
        if (std.mem.eql(u8, cmd, "import-copy")) {
            try store.switchTo(ctx.io, .{ .import_file = arg });
        } else {
            store.importFile(ctx.io, arg) catch |err| switch (err) {
                error.SessionIdTaken, error.InvalidSessionId, error.AmbiguousSession => {
                    try tui_render.printLine(ctx.io, "Session ID unavailable. Use /import-copy <path> for a fresh ID. Current session unchanged.");
                    return .handled;
                },
                else => return err,
            };
        }
        try tui_render.printLine(ctx.io, "Session imported. Working directory, tool permissions and model unchanged.");
        return .navigated;
    }
    if (std.mem.eql(u8, cmd, "fork") or std.mem.eql(u8, cmd, "clone")) {
        const store = ctx.store orelse return error.NoSessionStore;
        const is_clone = std.mem.eql(u8, cmd, "clone");
        const target: session_mod.Store.Destination = if (is_clone) blk: {
            if (arg.len == 0) break :blk .clone_active;
            if (std.mem.eql(u8, arg, "--all-branches")) break :blk .clone;
            try tui_render.printLine(ctx.io, "Usage: /clone [--all-branches]");
            return .handled;
        } else .{ .branch = if (arg.len > 0) arg else ctx.sess.lastEntryId() };
        store.switchTo(ctx.io, target) catch |err| switch (err) {
            error.EmptySession => {
                try tui_render.printLine(ctx.io, "No active branch to clone. Use /clone --all-branches to retain other branches.");
                return .handled;
            },
            error.UnknownEntry => {
                try tui_render.printLine(ctx.io, "Unknown entry. Use /tree to list entry IDs.");
                return .handled;
            },
            else => return err,
        };
        try tui_render.printLine(ctx.io, if (is_clone) "Session cloned." else "Branch forked.");
        return .navigated;
    }
    if (std.mem.eql(u8, cmd, "labels")) {
        const labels = try ctx.sess.labels(ctx.gpa);
        defer ctx.gpa.free(labels);
        if (labels.len == 0) try tui_render.printLine(ctx.io, "No labels. Use /label <entry-id> <name>.");
        for (labels) |item| {
            const line_out = try std.fmt.allocPrint(ctx.gpa, "{s}  {s}", .{ item.entryId, item.label });
            defer ctx.gpa.free(line_out);
            try tui_render.printLine(ctx.io, line_out);
        }
        return .handled;
    }
    if (std.mem.eql(u8, cmd, "label")) {
        const split = std.mem.indexOfAny(u8, arg, " \t") orelse {
            try tui_render.printLine(ctx.io, "Usage: /label <entry-id> <name|->");
            return .handled;
        };
        const id = arg[0..split];
        const value = std.mem.trim(u8, arg[split..], " \t");
        const name = if (std.mem.eql(u8, value, "-")) null else value;
        if (ctx.store) |store| try store.bookmark(ctx.io, id, name) else try ctx.sess.labelNow(ctx.io, id, name);
        try tui_render.printLine(ctx.io, if (name == null) "Label cleared." else "Label saved.");
        return .handled;
    }
    if (std.mem.eql(u8, cmd, "tree")) {
        if (arg.len > 0) {
            (if (ctx.store) |store| store.selectLeaf(ctx.io, arg) else ctx.sess.setTip(arg)) catch |err| switch (err) {
                error.UnknownEntry => {
                    try tui_render.printLine(ctx.io, "Unknown entry. Use /tree to list entry IDs.");
                    return .handled;
                },
                else => return err,
            };
        }
        const tree = try ctx.sess.treeSummary(ctx.gpa);
        defer ctx.gpa.free(tree);
        try tui_render.writeText(ctx.io, tree);
        return if (arg.len == 0) .handled else .navigated;
    }
    if (std.mem.eql(u8, cmd, "commands")) {
        if (ctx.live) |live| if (live.snapshot) |snap| {
            if (snap.commands.len == 0) try tui_render.printLine(ctx.io, "No Markdown commands loaded.");
            for (snap.commands) |command| {
                const line_out = try std.fmt.allocPrint(ctx.gpa, "/{s} [{s}] {s}", .{ command.name, command.sourceInfo.scope, command.description });
                defer ctx.gpa.free(line_out);
                try tui_render.printLine(ctx.io, line_out);
            }
        };
        return .handled;
    }
    if (std.mem.eql(u8, cmd, "tool-output")) {
        const live = ctx.live orelse return error.NoModelState;
        const prev = live.agent_cfg.verbose;
        live.agent_cfg.verbose = if (arg.len == 0) !prev else if (std.mem.eql(u8, arg, "on")) true else if (std.mem.eql(u8, arg, "off")) false else return error.InvalidToolOutput;
        try tui_render.printLine(ctx.io, if (live.agent_cfg.verbose) "Tool output: expanded" else "Tool output: collapsed");
        return .handled;
    }
    if (std.mem.eql(u8, cmd, "thinking")) {
        if (ctx.live) |live| {
            if (arg.len != 0) {
                const selection = @import("thinking_selection.zig");
                if (try selection.mappedLevels(ctx.gpa, live)) |levels| {
                    defer ctx.gpa.free(levels);
                    const chosen = if (std.mem.eql(u8, arg, "next"))
                        selection.next(levels, live.thinking orelse "off")
                    else
                        selection.canonical(levels, arg);
                    try live_state.applyThinking(live, chosen orelse return error.InvalidThinkingLevel);
                } else if (std.mem.eql(u8, arg, "next")) {
                    _ = try live_state.cycleThinking(live);
                } else try live_state.applyThinking(live, arg);
            }
            const msg = try std.fmt.allocPrint(ctx.gpa, "Thinking (prompt guidance): {s}", .{live.thinking orelse "off"});
            defer ctx.gpa.free(msg);
            try tui_render.printLine(ctx.io, msg);
        }
        return .handled;
    }
    if (std.mem.eql(u8, cmd, "reload")) {
        if (ctx.live) |live| {
            // Stage every resource before changing the live prompt, palette
            // or keymap. A bad file leaves the last good snapshot intact.
            const bindings = if (ctx.bindings != null) try ctx.keybindings_source.load(ctx.gpa, ctx.io) else null;
            const owner_auto = if (ctx.local_fullscreen and ctx.local_presentation != null and ctx.agent_dir != null)
                ctx.owner_palette_auto_rgb
            else
                null;
            const project_palettes = if (ctx.themes) |themes|
                themes.options.project_package_palette_filters and themes.options.package_themes and
                    !themes.options.disabled and themes.options.project_dir != null
            else
                false;
            const resources_first = if (live.snapshot) |snapshot|
                project_palettes and snapshot.opts.trusted and snapshot.opts.project_package_member_filters and
                    snapshot.opts.project_package_palette_filters and (!snapshot.opts.no_skills or !snapshot.opts.no_prompt_templates)
            else
                false;
            // That existing resource plan validates all enabled typed project
            // categories before either registered-package route opens contents.
            var staged_resources: ?live_state.StagedReload = if (resources_first)
                try live_state.stageResourceReload(live)
            else
                null;
            defer if (staged_resources) |*staged| staged.deinit(live.gpa);

            var replacement = if (ctx.themes) |themes|
                (if (owner_auto != null) try themes.reloadForOwnerDepth(ctx.io) else try themes.reload(ctx.io))
            else
                null;
            defer if (replacement) |*fresh| fresh.deinit();
            const presentation = if (ctx.local_fullscreen and ctx.local_presentation != null)
                (if (ctx.agent_dir) |dir| try @import("settings.zig").LocalPresentation.stage(ctx.gpa, ctx.io, dir) else null)
            else
                null;
            if (owner_auto) |auto_rgb| if (replacement) |*fresh| {
                try fresh.finishOwnerDepth(ctx.local_presentation.?.stagedPaletteRgb(presentation.?, auto_rgb));
            };
            const msg = if (staged_resources) |*staged| committed: {
                const summary = staged.commit(live);
                staged_resources = null;
                break :committed summary;
            } else try live_state.applyReload(live);
            defer ctx.gpa.free(msg);
            if (bindings) |map| ctx.bindings.?.* = map;
            if (presentation) |profile| ctx.local_presentation.?.commit(profile);
            if (replacement) |fresh| {
                const old = ctx.themes.?;
                old.deinit();
                old.* = fresh;
                replacement = null;
                tui_render.setPalette(old.registry.get());
            }
            try tui_render.printLine(ctx.io, msg);
        } else {
            // Discovery-only fallback (no live agent_cfg) — still reports disk state.
            var bundle = try context_mod.discoverTrusted(ctx.gpa, ctx.io, ctx.cwd, ctx.agent_dir, ctx.trust_project);
            defer bundle.deinit(ctx.gpa);
            const skills = try skills_mod.discoverTrusted(ctx.gpa, ctx.io, ctx.cwd, ctx.agent_dir, &.{}, ctx.trust_project);
            defer {
                for (skills) |*s| {
                    var mut = s.*;
                    mut.deinit(ctx.gpa);
                }
                ctx.gpa.free(skills);
            }
            const msg = try std.fmt.allocPrint(
                ctx.gpa,
                "Reloaded (no live agent): {d} context file(s), {d} skill(s)",
                .{ bundle.files.len, skills.len },
            );
            defer ctx.gpa.free(msg);
            try tui_render.printLine(ctx.io, msg);
        }
        return .handled;
    }
    if (std.mem.eql(u8, cmd, "hotkeys")) {
        try tui_render.printLine(ctx.io,
            \\Fullscreen on a supported terminal: default shortcuts (see active bindings below)
            \\  Left/right, Home/end, Ctrl+A/E, Ctrl+left/right. Ctrl+Home/End jump across a draft.
            \\  Ctrl+] then a character jumps forward; Ctrl+Alt+] jumps backward.
            \\  Up/down move between visible literal rows or recall typed prompts.
            \\  Page Up/Down move in menus or by visual rows in a multiline draft.
            \\  Tab completes slash names. In the suggestions, Up/Down select, Enter/Tab fills the draft.
            \\  Alt+Enter inserts a literal newline. Ctrl+C discards input.
            \\  Ctrl+U/K cut to line start/end; Ctrl+W or Alt+Backspace cut the previous word.
            \\  Alt+D or Alt+Delete cut the next word. Word cuts at a line edge remove only the separator.
            \\  Ctrl+D exits on empty input.
            \\  Ctrl+Y restores a cut, Alt+Y cycles cuts, Ctrl+- undoes within this draft.
            \\  Tree filters: Ctrl+A all, Ctrl+T hide tools, Ctrl+U users (empty query), Ctrl+L labels, Ctrl+O cycle.
            \\  Model scope: Ctrl+A select all, Ctrl+X clear, Space toggle, Enter apply.
            \\All modes:
            \\  Enter — send  |  /paste - multiline (/send or /cancel)  |  /quit — exit  |  /help — commands
        );
        const defaults = @import("../tui/keys.zig").Bindings{};
        const bindings = try (ctx.bindings orelse &defaults).describe(ctx.gpa);
        defer ctx.gpa.free(bindings);
        try tui_render.printLine(ctx.io, bindings);
        return .handled;
    }
    if (std.mem.eql(u8, cmd, "changelog")) {
        if (ctx.collapse_changelog) {
            try tui_render.printLine(ctx.io,
                \\pi-zig releases: Unreleased (parity work), 0.2.0 (native client), 0.1.0 (initial agent).
            );
            return .handled;
        }
        try tui_render.printLine(ctx.io,
            \\pi-zig changelog (summary):
            \\  Unreleased - branch labels, Pi exchange, context estimates, streaming, RPC, native SDK
            \\  0.2.0 - multiple providers, 7 tools, sessions, skills and modes
            \\  0.1.0 — minimal agent loop
        );
        return .handled;
    }
    if (std.mem.eql(u8, cmd, "copy")) {
        const selected = if (ctx.terminal_clipboard and ctx.local_fullscreen and std.mem.eql(u8, line, "/copy"))
            assistantTerminalCopyText(ctx.sess)
        else
            ctx.sess.lastAssistantText();
        if (selected) |t| {
            if (ctx.terminal_clipboard) try requestTerminalCopy(ctx, t) else try tui_render.printLine(ctx.io, t);
        } else {
            try tui_render.printLine(ctx.io, "(no assistant message yet)");
        }
        return .handled;
    }
    if (std.mem.eql(u8, cmd, "login")) {
        var it = std.mem.tokenizeAny(u8, arg, " \t");
        const prov = it.next() orelse {
            try tui_render.printLine(ctx.io, "usage: /login <provider> <api-key>");
            return .handled;
        };
        const key = it.next() orelse {
            try tui_render.printLine(ctx.io, "usage: /login <provider> <api-key>");
            return .handled;
        };
        if (ctx.agent_dir) |ad| {
            if (it.next() != null) return error.InvalidCredential;
            const env_key = try settings_mod.credentialKey(prov);
            try settings_mod.saveCredential(ctx.gpa, ctx.io, ad, env_key, key);
            try tui_render.printLine(ctx.io, "Stored locally as plaintext. Restart to use file credentials; environment keys take priority.");
        } else {
            try tui_render.printLine(ctx.io, "No agent dir; cannot store credentials.");
        }
        return .handled;
    }
    if (std.mem.eql(u8, cmd, "logout")) {
        if (ctx.agent_dir) |ad| {
            const provider = if (arg.len != 0) arg else ctx.provider.* orelse return error.UnknownProvider;
            const removed = try settings_mod.removeCredential(ctx.gpa, ctx.io, ad, try settings_mod.credentialKey(provider));
            try tui_render.printLine(ctx.io, if (removed) "Removed local key. This session and environment are unchanged." else "No local key for this provider.");
        }
        return .handled;
    }
    if (std.mem.eql(u8, cmd, "trust")) {
        try tui_render.printLine(ctx.io, if (ctx.trust_project)
            "Project resources: approved for this run. Restart with --no-approve to ignore them."
        else
            "Project resources: ignored. Restart with --approve to include trusted project files for one run.");
        try tui_render.printLine(ctx.io, "Trust is not saved. Tool permissions are separate.");
        return .handled;
    }
    if (std.mem.eql(u8, cmd, "share") or std.mem.eql(u8, cmd, "bug")) {
        try tui_render.printLine(ctx.io, "Remote publishing is unavailable. Nothing was sent. Use /export for a local copy.");
        return .handled;
    }
    if (std.mem.eql(u8, cmd, "settings")) {
        if (ctx.live) |live| {
            const cfg = live.agent_cfg;
            const names = try cfg.tool_filter.enabledNames(ctx.gpa);
            defer ctx.gpa.free(names);
            const tools = try std.mem.join(ctx.gpa, ",", names);
            defer ctx.gpa.free(tools);
            const line_out = try std.fmt.allocPrint(ctx.gpa,
                \\Current session:
                \\model={s} provider={s} thinking={s} max_turns={d} max_output_tokens={?d} max_request_bytes={?d}
                \\tools={s} read_only={} stream={} tool_output={}
                \\auto_compaction={} context_window={?d} retry={} trust_project={}
            , .{
                cfg.model orelse "(default)",            cfg.provider orelse "(default)", live.thinking orelse "off", cfg.max_turns, if (live.active_output_limit) |limit| limit.* else null, if (live.active_input_limits) |limits| limits.maxRequestBytes else null,
                if (tools.len == 0) "(none)" else tools, cfg.tool_filter.read_only,       cfg.stream,                 cfg.verbose,   cfg.auto_compact,                                        cfg.compaction.window(),
                cfg.retry.enabled,                       ctx.trust_project,
            });
            defer ctx.gpa.free(line_out);
            try tui_render.printLine(ctx.io, line_out);
            try tui_render.printLine(ctx.io, "Startup settings file defaults:");
        }
        try tui_render.printLine(ctx.io, ctx.settings_text);
        return .handled;
    }
    if (std.mem.eql(u8, cmd, "resume")) {
        if (arg.len > 0) {
            const store = ctx.store orelse return error.NoSessionStore;
            const resumed = if (native_origin) |receipt| store.resumeSessionWithNativeOrigin(ctx.io, arg, receipt) else store.resumeSession(ctx.io, arg);
            resumed catch |err| {
                try tui_render.printLine(ctx.io, @errorName(err));
                return .handled;
            };
            try tui_render.printLine(ctx.io, "Session resumed.");
            return .navigated;
        }
        if (ctx.session_dir) |sd| {
            const sessions = try session_mod.listSessionsForCwd(ctx.gpa, ctx.io, sd, ctx.cwd);
            defer session_mod.freeSessions(ctx.gpa, sessions);
            if (sessions.len == 0) {
                try tui_render.printLine(ctx.io, "(no sessions)");
            } else {
                for (sessions) |s| {
                    const msg = try std.fmt.allocPrint(ctx.gpa, "  {s}  {s}  {s}", .{ s.id, s.name, s.path });
                    defer ctx.gpa.free(msg);
                    try tui_render.printLine(ctx.io, msg);
                }
            }
        } else {
            try tui_render.printLine(ctx.io, "No session directory configured.");
        }
        return .handled;
    }

    try tui_render.printLine(ctx.io, "Unknown command. Try /help");
    return .handled;
}

test "slash session new model quit drive real session state" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    tui_render.setSilent(true);
    defer tui_render.setSilent(false);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    const tmp_path = path_buf[0..n];

    var store = try session_mod.Store.open(gpa, io, tmp_path, tmp_path, .{ .persist = false });
    defer store.deinit();
    const sess = &store.session;
    _ = try sess.appendMessage(null, "user", "hello", null, null);
    _ = try sess.appendMessage(sess.lastEntryId(), "assistant", "hi there", null, null);

    var model: ?[]const u8 = null;
    defer if (model) |m| gpa.free(m);
    var provider: ?[]const u8 = null;
    var model_owned = false;
    var client_model: []const u8 = "initial";
    var cfg = @import("../agent/loop.zig").AgentConfig{};
    var owned_sys: ?[]u8 = null;
    defer if (owned_sys) |s| gpa.free(s);
    var owned_ctx: ?[]u8 = null;
    defer if (owned_ctx) |c| gpa.free(c);

    var live = live_state.LiveState{
        .gpa = gpa,
        .io = io,
        .cwd = tmp_path,
        .agent_dir = null,
        .agent_cfg = &cfg,
        .owned_system = &owned_sys,
        .owned_context = &owned_ctx,
        .model_display = &model,
        .active_model = &client_model,
        .model_display_owned = &model_owned,
    };

    const ctx = SlashContext{
        .gpa = gpa,
        .io = io,
        .cwd = tmp_path,
        .sess = sess,
        .store = &store,
        .session_dir = null,
        .agent_dir = null,
        .model = &model,
        .provider = &provider,
        .settings_text = "settings:ok",
        .trust_project = true,
        .live = &live,
    };

    try std.testing.expect((try handle(ctx, "/model gpt-test")) == .handled);
    try std.testing.expectEqualStrings("gpt-test", model.?);
    try std.testing.expectEqualStrings("gpt-test", client_model);
    try std.testing.expect((try handle(ctx, "/name my-sess")) == .handled);
    try std.testing.expectEqualStrings("my-sess", sess.name);
    try std.testing.expect((try handle(ctx, "/compact")) == .handled);
    try std.testing.expect((try handle(ctx, "/clone --unexpected")) == .handled);
    try std.testing.expect((try handle(ctx, "/tree")) == .handled);
    try std.testing.expect((try handle(ctx, "/new")) == .navigated);
    try std.testing.expectEqual(@as(usize, 0), sess.entries.items.len);
    try std.testing.expect((try handle(ctx, "/quit")) == .quit);
    try std.testing.expect((try handle(ctx, "not a slash")) == .not_command);
}

test "dirty stale source save refuses native resume and new without a navigation receipt" {
    const t = std.testing;
    const gpa = t.allocator;
    const io = t.io;
    tui_render.setSilent(true);
    defer tui_render.setSilent(false);

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    const tmp_path = path_buf[0..n];
    const dir = std.Io.Dir.cwd();

    var store = try session_mod.Store.open(gpa, io, tmp_path, tmp_path, .{ .session_id = "failed-save-origin" });
    defer store.deinit();
    _ = try store.session.appendMessage(null, "user", "owned source row", null, null);
    try store.save(io);
    const source_path = try gpa.dupe(u8, store.path.?);
    defer gpa.free(source_path);
    const source_tip = try gpa.dupe(u8, store.session.lastEntryId().?);
    defer gpa.free(source_tip);
    const source_digest = store.session.saved_hash;
    try t.expect(source_digest != null);

    var target = try session_mod.Store.open(gpa, io, tmp_path, tmp_path, .{ .session_id = "failed-save-target" });
    defer target.deinit();
    _ = try target.session.appendMessage(null, "assistant", "native target row", null, null);
    try target.save(io);
    const target_path = try gpa.dupe(u8, target.path.?);
    defer gpa.free(target_path);
    const target_bytes = try dir.readFileAlloc(io, target_path, gpa, .limited(1024 * 1024));
    defer gpa.free(target_bytes);
    const source_bytes = try dir.readFileAlloc(io, source_path, gpa, .limited(1024 * 1024));
    defer gpa.free(source_bytes);

    try store.session.setName("unsaved source title");
    const changed = try std.mem.concat(gpa, u8, &.{ source_bytes, "\n" });
    defer gpa.free(changed);
    try dir.writeFile(io, .{ .sub_path = source_path, .data = changed });
    try t.expectError(error.SessionChanged, store.ensureCurrent(io));

    var model: ?[]const u8 = null;
    var provider: ?[]const u8 = null;
    const ctx = SlashContext{
        .gpa = gpa,
        .io = io,
        .cwd = tmp_path,
        .sess = &store.session,
        .store = &store,
        .session_dir = tmp_path,
        .agent_dir = null,
        .model = &model,
        .provider = &provider,
        .settings_text = "",
        .local_fullscreen = true,
        .local_transcript_viewport = true,
        .program_status = .{ .io = io, .enabled = true },
    };

    var native_origin = true;
    try t.expectEqual(SlashResult.handled, try handleWithNativeResumeOrigin(ctx, "/resume failed-save-target", &native_origin));
    try t.expect(!native_origin);
    try t.expectEqualStrings("failed-save-origin", store.session.id);

    native_origin = true;
    try t.expectError(error.SessionChanged, store.resumeListedWithNativeOrigin(io, target_path, tmp_path, &native_origin));
    try t.expect(!native_origin);
    try t.expectEqualStrings("failed-save-origin", store.session.id);

    try t.expectError(error.SessionChanged, handle(ctx, "/new"));
    try t.expectError(error.SessionChanged, handle(ctx, "/clone"));
    try t.expectError(error.SessionChanged, store.forkBefore(io, gpa, source_tip));
    try t.expectEqualStrings("failed-save-origin", store.session.id);
    try t.expectEqualStrings(source_path, store.path.?);
    try t.expectEqualStrings(source_tip, store.session.lastEntryId().?);
    try t.expectEqualStrings("unsaved source title", store.session.name);
    try t.expect(store.session.dirty and store.exists);
    try t.expectEqualDeep(source_digest, store.session.saved_hash);

    const source_after = try dir.readFileAlloc(io, source_path, gpa, .limited(1024 * 1024));
    defer gpa.free(source_after);
    const target_after = try dir.readFileAlloc(io, target_path, gpa, .limited(1024 * 1024));
    defer gpa.free(target_after);
    try t.expectEqualStrings(changed, source_after);
    try t.expectEqualStrings(target_bytes, target_after);
    const rows = try session_mod.listSessions(gpa, io, tmp_path);
    defer session_mod.freeSessions(gpa, rows);
    try t.expectEqual(@as(usize, 2), rows.len);
}

test "handle /reload applies AGENTS.md into live agent_cfg" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    tui_render.setSilent(true);
    defer tui_render.setSilent(false);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    const tmp_path = path_buf[0..n];

    const agents = try std.fs.path.join(gpa, &.{ tmp_path, "AGENTS.md" });
    defer gpa.free(agents);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = agents, .data = "reload-v1" });

    var sess = try session_mod.Session.init(gpa, "reload-test", tmp_path);
    defer sess.deinit();
    var model: ?[]const u8 = null;
    var provider: ?[]const u8 = null;
    var model_owned = false;
    var cfg = @import("../agent/loop.zig").AgentConfig{};
    var owned_sys: ?[]u8 = null;
    defer if (owned_sys) |s| gpa.free(s);
    var owned_ctx: ?[]u8 = null;
    defer if (owned_ctx) |c| gpa.free(c);

    var live = live_state.LiveState{
        .gpa = gpa,
        .io = io,
        .cwd = tmp_path,
        .agent_dir = null,
        .trust_project = true,
        .agent_cfg = &cfg,
        .owned_system = &owned_sys,
        .owned_context = &owned_ctx,
        .model_display = &model,
        .active_model = null,
        .model_display_owned = &model_owned,
    };
    const ctx = SlashContext{
        .gpa = gpa,
        .io = io,
        .cwd = tmp_path,
        .sess = &sess,
        .store = null,
        .session_dir = null,
        .agent_dir = null,
        .model = &model,
        .provider = &provider,
        .settings_text = "",
        .trust_project = true,
        .live = &live,
    };

    try std.testing.expect((try handle(ctx, "/reload")) == .handled);
    try std.testing.expect(std.mem.indexOf(u8, cfg.context_prompt, "reload-v1") != null);

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = agents, .data = "reload-v2-APPLIED" });
    try std.testing.expect((try handle(ctx, "/reload")) == .handled);
    try std.testing.expect(std.mem.indexOf(u8, cfg.context_prompt, "reload-v2-APPLIED") != null);
}

test "combined typed project reload refuses either relative identity before registered package probes" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    const resources = @import("resources.zig");
    const packages = @import("packages.zig");
    const keys = @import("../tui/keys.zig");

    tui_render.setSilent(true);
    defer tui_render.setSilent(false);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();

    const bundle = "m04-typed-relative-bundle";
    const relative = "./" ++ bundle;
    const held = "work/.pi/" ++ bundle;
    const legacy = "work/" ++ bundle;
    const prompt = "prompts/m04-typed-relative-picked.md";
    const other_prompt = "prompts/m04-typed-relative-withheld.md";
    const palette = "palettes/m04-typed-relative-picked.json";
    const other_palette = "palettes/m04-typed-relative-withheld.json";
    const policy_path = "work/.pi/settings.json";
    const owner_path = "profile/settings.json";
    const settings_binding_path = "profile/keybindings.json";

    const Selector = struct {
        source: []const u8,
        prompts: ?[]const []const u8 = null,
        themes: ?[]const []const u8 = null,
    };
    const Fixture = struct {
        fn write(dir: Io.Dir, path: []const u8, data: []const u8) !void {
            try dir.writeFile(t.io, .{ .sub_path = path, .data = data });
        }

        fn policy(alloc: std.mem.Allocator, dir: Io.Dir, selector: Selector) !void {
            const data = try std.json.Stringify.valueAlloc(alloc, .{ .packages = [_]Selector{selector} }, .{ .emit_null_optional_fields = false });
            try write(dir, policy_path, data);
        }

        fn registry(alloc: std.mem.Allocator, dir: Io.Dir, rows: []const packages.Package) !void {
            const data = try std.json.Stringify.valueAlloc(alloc, rows, .{ .emit_null_optional_fields = false });
            try write(dir, "work/.pi/packages.json", data);
        }

        fn bundleFiles(alloc: std.mem.Allocator, dir: Io.Dir, comptime root: []const u8, name: []const u8, label: []const u8, index: u8, body: []const u8) !void {
            try dir.createDirPath(t.io, root ++ "/prompts");
            try dir.createDirPath(t.io, root ++ "/palettes");
            const manifest = try std.json.Stringify.valueAlloc(alloc, .{
                .name = name,
                .pi = .{
                    .prompts = [_][]const u8{ prompt, other_prompt },
                    .themes = [_][]const u8{ palette, other_palette },
                },
            }, .{});
            try write(dir, root ++ "/package.json", manifest);
            try write(dir, root ++ "/" ++ prompt, body);
            try write(dir, root ++ "/" ++ other_prompt, "Fictional unfiltered prompt.");
            const payload = try std.json.Stringify.valueAlloc(alloc, .{ .name = label, .colors = .{ .accent = index } }, .{});
            try write(dir, root ++ "/" ++ palette, payload);
            try write(dir, root ++ "/" ++ other_palette, "{\"name\":\"withheld-fixture-palette\",\"colors\":{\"accent\":11}}");
        }

        fn expectPrompt(alloc: std.mem.Allocator, snapshot: *const resources.Snapshot, body: []const u8) !void {
            const expanded = (try snapshot.expand(alloc, "/m04-typed-relative-picked", "offline", "fixture")) orelse return error.TestUnexpectedResult;
            try t.expectEqualStrings(body, expanded);
            for (snapshot.commands) |command| {
                if (std.mem.eql(u8, command.name, "m04-typed-relative-picked")) {
                    try t.expectEqualStrings("m04-held-project", command.sourceInfo.source);
                    return;
                }
            }
            return error.TestUnexpectedResult;
        }
    };

    const Probe = struct {
        threadlocal var package_ops: [3]usize = .{ 0, 0, 0 };
        threadlocal var settings_opens: usize = 0;
        threadlocal var block_packages = false;

        fn reset(block: bool) void {
            package_ops = .{ 0, 0, 0 };
            settings_opens = 0;
            block_packages = block;
        }

        fn fixturePackagePath(path: []const u8) bool {
            const leaf = std.fs.path.basename(path);
            return std.mem.eql(u8, leaf, bundle) or std.mem.eql(u8, leaf, "package.json") or
                std.mem.startsWith(u8, leaf, "m04-typed-relative-");
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (fixturePackagePath(path)) {
                package_ops[0] += 1;
                if (block_packages) return error.AccessDenied;
            }
            return t.io.vtable.dirStatFile(userdata, dir, path, opts);
        }

        fn openFile(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (std.mem.eql(u8, std.fs.path.basename(path), "settings.json")) settings_opens += 1;
            if (fixturePackagePath(path)) {
                package_ops[1] += 1;
                if (block_packages) return error.AccessDenied;
            }
            const file = try t.io.vtable.dirOpenFile(userdata, dir, path, opts);
            // The counted wrapper changes the open function pointer used by
            // the package reader to recognize Windows 0.16 Threaded handles.
            const target = @import("builtin");
            if (comptime target.os.tag == .windows and std.mem.eql(u8, target.zig_version_string, "0.16.0")) {
                const threaded = Io.Threaded.global_single_threaded.io().vtable;
                const leaf = std.fs.path.basename(path);
                if ((std.mem.eql(u8, leaf, "package.json") or
                    std.mem.eql(u8, leaf, std.fs.path.basename(palette)) or
                    std.mem.eql(u8, leaf, std.fs.path.basename(other_palette))) and
                    opts.mode == .read_only and !opts.allow_directory and !opts.follow_symlinks and opts.resolve_beneath and
                    t.io.vtable.dirOpenFile == threaded.dirOpenFile and t.io.vtable.fileReadPositional == threaded.fileReadPositional)
                {
                    var adjusted = file;
                    adjusted.flags.nonblocking = true;
                    return adjusted;
                }
            }
            return file;
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (fixturePackagePath(path)) {
                package_ops[2] += 1;
                if (block_packages) return error.AccessDenied;
            }
            return t.io.vtable.dirOpenDir(userdata, dir, path, opts);
        }
    };

    try tmp.dir.createDirPath(plain, "profile");
    try Fixture.bundleFiles(a, tmp.dir, held, "m04-held-project", "m04-held-choice", 42, "First fictional kept prompt.");
    try Fixture.bundleFiles(a, tmp.dir, legacy, "m04-legacy-project", "m04-legacy-choice", 67, "Legacy fictional kept prompt.");
    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const key_path = try std.fs.path.join(a, &.{ profile, "keybindings.json" });
    const held_row: packages.Package = .{ .name = "m04-held-project", .path = try tmp.dir.realPathFileAlloc(plain, held, a) };
    const legacy_row: packages.Package = .{ .name = "m04-legacy-project", .path = try tmp.dir.realPathFileAlloc(plain, legacy, a) };
    const first: Selector = .{ .source = relative, .prompts = &.{prompt}, .themes = &.{palette} };
    try Fixture.registry(a, tmp.dir, &.{held_row});
    try Fixture.policy(a, tmp.dir, first);
    try Fixture.write(tmp.dir, "work/.pi/SYSTEM.md", "First fictional system.");
    try Fixture.write(tmp.dir, owner_path, "{\"autocompleteMaxVisible\":5}");
    try Fixture.write(tmp.dir, settings_binding_path, "{\"app.message.copy\":\"f6\"}");

    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.openFile;
    table.dirOpenDir = Probe.openDir;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    Probe.reset(false);
    defer Probe.reset(false);

    var snapshot = try resources.Snapshot.load(gpa, io, cwd, profile, .{
        .trusted = true,
        .no_context_files = true,
        .no_skills = true,
        .project_package_member_filters = true,
        .project_package_palette_filters = true,
        .no_default_append_system_prompt = true,
    });
    defer snapshot.deinit();
    var themes = try theme.Snapshot.init(gpa, io, .{
        .agent_dir = profile,
        .project_dir = cwd,
        .paths = &.{},
        .disabled = false,
        .package_themes = true,
        .project_package_palette_filters = true,
    });
    defer themes.deinit();
    defer tui_render.setPalette(.{});
    try themes.registry.select("m04-held-choice");
    try t.expectError(error.UnknownTheme, themes.registry.select("withheld-fixture-palette"));
    try t.expect((try snapshot.expand(a, "/m04-typed-relative-withheld", "offline", "fixture")) == null);
    try Fixture.expectPrompt(a, &snapshot, "First fictional kept prompt.");
    try t.expectEqualStrings("\x1b[38;5;42m", themes.registry.get().accent);

    var presentation = try settings_mod.LocalPresentation.stage(gpa, io, profile);
    const binding_source: keys.Source = .{ .profile = key_path };
    var bindings = try binding_source.load(gpa, io);
    try t.expectEqual(@as(usize, 5), presentation.autocomplete_max_visible);
    try t.expect(bindings.copiesMessage(.f6) and !bindings.copiesMessage(.@"ctrl+x"));

    var sess = try session_mod.Session.init(gpa, "m04-typed-package-reload", cwd);
    defer sess.deinit();
    var model: ?[]const u8 = null;
    var provider: ?[]const u8 = null;
    var model_owned = false;
    var owned_system: ?[]u8 = try snapshot.systemPrompt(gpa, null);
    defer if (owned_system) |memory| gpa.free(memory);
    var owned_context: ?[]u8 = try gpa.dupe(u8, snapshot.context_prompt);
    defer if (owned_context) |memory| gpa.free(memory);
    var cfg = @import("../agent/loop.zig").AgentConfig{ .system_prompt = owned_system.?, .context_prompt = owned_context.? };
    var live: LiveState = .{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .agent_dir = profile,
        .trust_project = true,
        .snapshot = &snapshot,
        .agent_cfg = &cfg,
        .owned_system = &owned_system,
        .owned_context = &owned_context,
        .model_display = &model,
        .model_display_owned = &model_owned,
    };
    const ctx: SlashContext = .{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .sess = &sess,
        .session_dir = null,
        .agent_dir = profile,
        .model = &model,
        .provider = &provider,
        .settings_text = "",
        .live = &live,
        .themes = &themes,
        .local_presentation = &presentation,
        .local_fullscreen = true,
        .bindings = &bindings,
        .keybindings_source = binding_source,
    };

    const old_system = cfg.system_prompt.ptr;
    const old_context = cfg.context_prompt.ptr;
    const old_commands = snapshot.commands.ptr;
    const old_palette = themes.arena;
    const old_presentation = presentation;
    const old_bindings = bindings;
    try Fixture.write(tmp.dir, "work/.pi/SYSTEM.md", "Fresh fictional system.");
    try Fixture.bundleFiles(a, tmp.dir, held, held_row.name, "m04-held-choice", 77, "Fresh fictional kept prompt.");
    try Fixture.write(tmp.dir, owner_path, "{\"autocompleteMaxVisible\":9}");
    try Fixture.write(tmp.dir, settings_binding_path, "{\"app.message.copy\":\"ctrl+x\"}");
    try Fixture.registry(a, tmp.dir, &.{ held_row, legacy_row });

    for ([_]Selector{
        .{ .source = relative, .prompts = &.{prompt} },
        .{ .source = relative, .themes = &.{palette} },
        first,
    }) |selection| {
        try Fixture.policy(a, tmp.dir, selection);
        Probe.reset(true);
        try t.expectError(error.AmbiguousProjectPackageMemberSource, handle(ctx, "/reload"));
        try t.expectEqualSlices(usize, &.{ 0, 0, 0 }, &Probe.package_ops);
        try t.expectEqual(@as(usize, 1), Probe.settings_opens);
        try t.expect(snapshot.commands.ptr == old_commands and themes.arena == old_palette);
        try t.expect(cfg.system_prompt.ptr == old_system and cfg.context_prompt.ptr == old_context);
        try t.expect(std.meta.eql(presentation, old_presentation));
        try t.expect(std.meta.eql(bindings, old_bindings));
        try Fixture.expectPrompt(a, &snapshot, "First fictional kept prompt.");
        try t.expectEqualStrings("\x1b[38;5;42m", themes.registry.get().accent);
    }

    const explicit = try std.fmt.allocPrint(a, "path:{s}", .{held_row.path});
    try Fixture.policy(a, tmp.dir, .{ .source = explicit, .prompts = &.{prompt}, .themes = &.{palette} });
    // A later-stage error must also discard already-staged resources and
    // palettes as well as the staged keymap, not just fail during selection.
    try Fixture.write(tmp.dir, owner_path, "{\"autocompleteMaxVisible\":\"fictional invalid value\"}");
    Probe.reset(false);
    try t.expectError(error.InvalidAutocompleteSize, handle(ctx, "/reload"));
    try t.expect(Probe.package_ops[1] != 0);
    try t.expectEqual(@as(usize, 5), Probe.settings_opens);
    try t.expect(snapshot.commands.ptr == old_commands and themes.arena == old_palette);
    try t.expect(cfg.system_prompt.ptr == old_system and cfg.context_prompt.ptr == old_context);
    try t.expect(std.meta.eql(presentation, old_presentation));
    try t.expect(std.meta.eql(bindings, old_bindings));
    try Fixture.expectPrompt(a, &snapshot, "First fictional kept prompt.");
    try t.expectEqualStrings("\x1b[38;5;42m", themes.registry.get().accent);

    try Fixture.write(tmp.dir, owner_path, "{\"autocompleteMaxVisible\":9}");
    Probe.reset(false);
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try t.expectEqual(@as(usize, 5), Probe.settings_opens);
    try Fixture.expectPrompt(a, &snapshot, "Fresh fictional kept prompt.");
    try t.expect(std.mem.indexOf(u8, cfg.system_prompt, "Fresh fictional system.") != null);
    try t.expectEqualStrings("m04-held-choice", themes.registry.get().name);
    try t.expectEqualStrings("\x1b[38;5;77m", themes.registry.get().accent);
    try t.expectEqual(@as(usize, 9), presentation.autocomplete_max_visible);
    try t.expect(!bindings.copiesMessage(.f6) and bindings.copiesMessage(.@"ctrl+x"));

    // With both Markdown categories off, a Markdown-only selector remains
    // inert. The existing palette-only route may read its admitted packages.
    var no_markdown = snapshot.opts;
    no_markdown.no_prompt_templates = true;
    try Fixture.policy(a, tmp.dir, .{ .source = relative, .prompts = &.{prompt} });
    Probe.reset(false);
    var empty = try resources.Snapshot.load(gpa, io, cwd, profile, no_markdown);
    defer empty.deinit();
    try t.expectEqual(@as(usize, 0), empty.commands.len);
    try t.expectEqualSlices(usize, &.{ 0, 0, 0 }, &Probe.package_ops);
    live.snapshot = &empty;
    Probe.reset(false);
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try t.expectEqual(@as(usize, 3), Probe.settings_opens);
    try t.expect(Probe.package_ops[1] != 0);
    try t.expectEqual(@as(usize, 0), empty.commands.len);

    // With both Markdown categories still off, Theme itself must refuse
    // the ambiguous palette selector before probing any registered package.
    try t.expect(empty.opts.no_skills and empty.opts.no_prompt_templates);
    const before_palette_only_refusal = .{
        .commands = empty.commands.ptr,
        .system = cfg.system_prompt.ptr,
        .context = cfg.context_prompt.ptr,
        .arena = themes.arena,
        .name = try a.dupe(u8, themes.registry.get().name),
        .accent = try a.dupe(u8, themes.registry.get().accent),
        .presentation = presentation,
        .bindings = bindings,
    };
    try Fixture.policy(a, tmp.dir, .{ .source = relative, .themes = &.{palette} });
    Probe.reset(true);
    try t.expectError(error.AmbiguousProjectPackageMemberSource, handle(ctx, "/reload"));
    try t.expectEqualSlices(usize, &.{ 0, 0, 0 }, &Probe.package_ops);
    try t.expectEqual(@as(usize, 2), Probe.settings_opens);
    try t.expect(live.snapshot == @as(?*resources.Snapshot, &empty));
    try t.expect(empty.commands.ptr == before_palette_only_refusal.commands);
    try t.expectEqual(@as(usize, 0), empty.commands.len);
    try t.expect(cfg.system_prompt.ptr == before_palette_only_refusal.system);
    try t.expect(cfg.context_prompt.ptr == before_palette_only_refusal.context);
    try t.expect(themes.arena == before_palette_only_refusal.arena);
    try t.expectEqualStrings(before_palette_only_refusal.name, themes.registry.get().name);
    try t.expectEqualStrings(before_palette_only_refusal.accent, themes.registry.get().accent);
    try t.expect(std.meta.eql(presentation, before_palette_only_refusal.presentation));
    try t.expect(std.meta.eql(bindings, before_palette_only_refusal.bindings));
}

test "held project identity and personal palette subtraction share the staged resource transaction" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    const resources = @import("resources.zig");
    const packages = @import("packages.zig");
    const keys = @import("../tui/keys.zig");

    tui_render.setSilent(true);
    defer tui_render.setSilent(false);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();

    const bundle = "m04-unified-typed";
    const held = "work/.pi/" ++ bundle;
    const legacy = "work/" ++ bundle;
    const empty_bundle = "m04-unified-empty";
    const empty_root = "work/.pi/" ++ empty_bundle;
    const personal_bundle = "m04-unified-personal";
    const personal_root = "profile/" ++ personal_bundle;
    const unknown_root = "unified-unregistered";
    const prompt = "prompts/unified-picked.md";
    const project_palette = "palettes/unified-project.json";
    const keep = "palettes/unified-keep.json";
    const drop = "palettes/unified-drop.json";
    const drop_extra = "palettes/unified-drop-extra.json";
    const unselected_palette = "palettes/unified-unselected.json";
    const personal_prompt_keep = "prompts/unified-personal-keep.md";
    const personal_prompt_drop = "prompts/unified-personal-drop.md";
    const personal_prompt_drop_extra = "prompts/unified-personal-drop-extra.md";
    const personal_prompt_unselected = "prompts/unified-personal-unselected.md";
    const empty_palette = "themes/unified-empty.json";
    const policy_path = "work/.pi/settings.json";
    const owner_path = "profile/settings.json";
    const binding_path = "profile/keybindings.json";

    const Selector = struct {
        source: []const u8,
        autoload: ?bool = null,
        prompts: ?[]const []const u8 = null,
        themes: ?[]const []const u8 = null,
    };
    const Fixture = struct {
        fn write(dir: Io.Dir, path: []const u8, data: []const u8) !void {
            try dir.writeFile(t.io, .{ .sub_path = path, .data = data });
        }

        fn policy(alloc: std.mem.Allocator, dir: Io.Dir, entries: []const Selector) !void {
            const raw = try std.json.Stringify.valueAlloc(alloc, .{ .packages = entries }, .{ .emit_null_optional_fields = false });
            try write(dir, policy_path, raw);
        }

        fn registry(alloc: std.mem.Allocator, dir: Io.Dir, path: []const u8, rows: []const packages.Package) !void {
            const raw = try std.json.Stringify.valueAlloc(alloc, rows, .{ .emit_null_optional_fields = false });
            try write(dir, path, raw);
        }

        fn owner(alloc: std.mem.Allocator, dir: Io.Dir, visible: usize) !void {
            return ownerWithPrompts(alloc, dir, visible, &.{});
        }

        fn ownerWithPrompts(alloc: std.mem.Allocator, dir: Io.Dir, visible: usize, prompts: []const []const u8) !void {
            return ownerWithMembers(alloc, dir, visible, prompts, &.{ keep, drop });
        }

        fn ownerWithMembers(alloc: std.mem.Allocator, dir: Io.Dir, visible: usize, prompts: []const []const u8, palettes: []const []const u8) !void {
            const raw = try std.json.Stringify.valueAlloc(alloc, .{
                .autocompleteMaxVisible = visible,
                .packages = [_]Selector{.{ .source = "./" ++ personal_bundle, .prompts = prompts, .themes = palettes }},
            }, .{ .emit_null_optional_fields = false });
            try write(dir, owner_path, raw);
        }

        fn projectFiles(alloc: std.mem.Allocator, dir: Io.Dir, comptime root: []const u8, name: []const u8, color: u8, text: []const u8) !void {
            try dir.createDirPath(t.io, root ++ "/prompts");
            try dir.createDirPath(t.io, root ++ "/palettes");
            const raw = try std.json.Stringify.valueAlloc(alloc, .{
                .name = name,
                .pi = .{ .prompts = [_][]const u8{prompt}, .themes = [_][]const u8{project_palette} },
            }, .{});
            try write(dir, root ++ "/package.json", raw);
            try write(dir, root ++ "/" ++ prompt, text);
            const palette_raw = try std.json.Stringify.valueAlloc(alloc, .{ .name = "unified-project-color", .colors = .{ .accent = color } }, .{});
            try write(dir, root ++ "/" ++ project_palette, palette_raw);
        }

        fn expectPrompt(alloc: std.mem.Allocator, snapshot: *const resources.Snapshot, body: []const u8) !void {
            const expanded = (try snapshot.expand(alloc, "/unified-picked", "offline", "fixture")) orelse return error.TestUnexpectedResult;
            try t.expectEqualStrings(body, expanded);
        }
    };

    const Probe = struct {
        threadlocal var total: usize = 0;
        threadlocal var personal: usize = 0;
        threadlocal var kept: usize = 0;
        threadlocal var denied: usize = 0;
        threadlocal var empty_leaf: usize = 0;
        threadlocal var denied_prompt: usize = 0;
        threadlocal var kept_prompt: usize = 0;
        threadlocal var unselected: usize = 0;
        threadlocal var block = false;
        threadlocal var block_drop = true;
        threadlocal var block_keep = false;

        fn reset(refuse: bool) void {
            total = 0;
            personal = 0;
            kept = 0;
            denied = 0;
            empty_leaf = 0;
            denied_prompt = 0;
            kept_prompt = 0;
            unselected = 0;
            block = refuse;
            block_drop = true;
            block_keep = false;
        }

        fn observe(path: []const u8) bool {
            const leaf = std.fs.path.basename(path);
            if (std.mem.eql(u8, leaf, personal_bundle)) personal += 1;
            if (std.mem.eql(u8, leaf, std.fs.path.basename(keep))) kept += 1;
            if (std.mem.eql(u8, leaf, std.fs.path.basename(drop)) or std.mem.eql(u8, leaf, std.fs.path.basename(drop_extra))) denied += 1;
            if (std.mem.eql(u8, leaf, std.fs.path.basename(empty_palette))) empty_leaf += 1;
            if (std.mem.eql(u8, leaf, std.fs.path.basename(personal_prompt_drop)) or std.mem.eql(u8, leaf, std.fs.path.basename(personal_prompt_drop_extra))) denied_prompt += 1;
            if (std.mem.eql(u8, leaf, std.fs.path.basename(personal_prompt_keep))) kept_prompt += 1;
            if (std.mem.eql(u8, leaf, std.fs.path.basename(personal_prompt_unselected)) or std.mem.eql(u8, leaf, std.fs.path.basename(unselected_palette))) unselected += 1;
            if (std.mem.eql(u8, leaf, bundle) or std.mem.eql(u8, leaf, empty_bundle) or
                std.mem.eql(u8, leaf, personal_bundle) or std.mem.eql(u8, leaf, "package.json") or
                std.mem.startsWith(u8, leaf, "unified-"))
            {
                total += 1;
                return true;
            }
            return false;
        }

        fn blocked(path: []const u8) bool {
            const observed = observe(path);
            const leaf = std.fs.path.basename(path);
            return (observed and block) or std.mem.eql(u8, leaf, unknown_root) or
                std.mem.eql(u8, leaf, std.fs.path.basename(personal_prompt_unselected)) or std.mem.eql(u8, leaf, std.fs.path.basename(unselected_palette)) or
                (block_drop and (std.mem.eql(u8, leaf, std.fs.path.basename(drop)) or std.mem.eql(u8, leaf, std.fs.path.basename(drop_extra)) or
                    std.mem.eql(u8, leaf, std.fs.path.basename(personal_prompt_drop)) or std.mem.eql(u8, leaf, std.fs.path.basename(personal_prompt_drop_extra)))) or
                (block_keep and (std.mem.eql(u8, leaf, std.fs.path.basename(keep)) or std.mem.eql(u8, leaf, std.fs.path.basename(personal_prompt_keep))));
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (blocked(path)) return error.AccessDenied;
            return t.io.vtable.dirStatFile(userdata, dir, path, opts);
        }

        fn openFile(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (blocked(path)) return error.AccessDenied;
            var file = try t.io.vtable.dirOpenFile(userdata, dir, path, opts);
            // The test decorator changes the open pointer used by the native
            // pinned Windows Threaded package reader to recognize its handle.
            const target = @import("builtin");
            if (comptime target.os.tag == .windows and std.mem.eql(u8, target.zig_version_string, "0.16.0")) {
                const native = Io.Threaded.global_single_threaded.io().vtable;
                const leaf = std.fs.path.basename(path);
                if ((std.mem.eql(u8, leaf, "package.json") or std.mem.eql(u8, leaf, std.fs.path.basename(project_palette)) or
                    std.mem.eql(u8, leaf, std.fs.path.basename(keep)) or std.mem.eql(u8, leaf, std.fs.path.basename(drop)) or
                    std.mem.eql(u8, leaf, std.fs.path.basename(drop_extra)) or std.mem.eql(u8, leaf, std.fs.path.basename(empty_palette))) and
                    opts.mode == .read_only and !opts.allow_directory and !opts.follow_symlinks and opts.resolve_beneath and
                    t.io.vtable.dirOpenFile == native.dirOpenFile and t.io.vtable.fileReadPositional == native.fileReadPositional)
                    file.flags.nonblocking = true;
            }
            return file;
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (blocked(path)) return error.AccessDenied;
            return t.io.vtable.dirOpenDir(userdata, dir, path, opts);
        }
    };

    try Fixture.projectFiles(a, tmp.dir, held, "unified-held", 42, "First fictional unified prompt.");
    try Fixture.projectFiles(a, tmp.dir, legacy, "unified-legacy", 67, "Legacy fictional prompt.");
    try tmp.dir.createDirPath(plain, empty_root ++ "/themes");
    try Fixture.write(tmp.dir, empty_root ++ "/package.json", "{\"name\":\"unified-empty\",\"pi\":{}}");
    try Fixture.write(tmp.dir, empty_root ++ "/" ++ empty_palette, "{\"name\":\"unified-empty-color\",\"colors\":{\"accent\":51}}");
    try tmp.dir.createDirPath(plain, unknown_root);
    try tmp.dir.createDirPath(plain, personal_root ++ "/palettes");
    try tmp.dir.createDirPath(plain, personal_root ++ "/prompts");
    try Fixture.write(tmp.dir, personal_root ++ "/package.json", "{\"name\":\"unified-personal\",\"pi\":{\"themes\":[\"" ++ keep ++ "\",\"" ++ drop ++ "\",\"" ++ drop_extra ++ "\",\"" ++ unselected_palette ++ "\"],\"prompts\":[\"" ++ personal_prompt_keep ++ "\",\"" ++ personal_prompt_drop ++ "\",\"" ++ personal_prompt_drop_extra ++ "\",\"" ++ personal_prompt_unselected ++ "\"]}}");
    try Fixture.write(tmp.dir, personal_root ++ "/" ++ keep, "{\"name\":\"unified-personal-keep\",\"colors\":{\"accent\":27}}");
    try Fixture.write(tmp.dir, personal_root ++ "/" ++ drop, "{\"name\":\"unified-personal-drop\",\"colors\":{\"accent\":37}}");
    try Fixture.write(tmp.dir, personal_root ++ "/" ++ drop_extra, "{\"name\":\"unified-personal-drop-extra\",\"colors\":{\"accent\":57}}");
    try Fixture.write(tmp.dir, personal_root ++ "/" ++ unselected_palette, "{\"name\":\"unified-personal-unselected\",\"colors\":{\"accent\":47}}");
    try Fixture.write(tmp.dir, personal_root ++ "/" ++ personal_prompt_keep, "Retained fictional personal prompt.");
    try Fixture.write(tmp.dir, personal_root ++ "/" ++ personal_prompt_drop, "Excluded fictional personal prompt.");
    try Fixture.write(tmp.dir, personal_root ++ "/" ++ personal_prompt_drop_extra, "Excluded extra fictional personal prompt.");
    try Fixture.write(tmp.dir, personal_root ++ "/" ++ personal_prompt_unselected, "Unselected fictional personal prompt.");

    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const key_path = try std.fs.path.join(a, &.{ profile, "keybindings.json" });
    const held_row: packages.Package = .{ .name = "unified-held", .path = try tmp.dir.realPathFileAlloc(plain, held, a) };
    const legacy_row: packages.Package = .{ .name = "unified-legacy", .path = try tmp.dir.realPathFileAlloc(plain, legacy, a) };
    const empty_row: packages.Package = .{ .name = "unified-empty", .path = try tmp.dir.realPathFileAlloc(plain, empty_root, a) };
    const personal_row: packages.Package = .{ .name = "unified-personal", .path = try tmp.dir.realPathFileAlloc(plain, personal_root, a) };
    const personal_key = try std.fmt.allocPrint(a, "path:{s}", .{personal_row.path});
    const unknown = try tmp.dir.realPathFileAlloc(plain, unknown_root, a);
    const initial = [_]Selector{
        .{ .source = "./" ++ bundle, .prompts = &.{prompt}, .themes = &.{project_palette} },
        .{ .source = "./" ++ empty_bundle, .prompts = &.{} },
        .{ .source = personal_key, .autoload = false, .themes = &.{"-" ++ drop} },
    };
    try Fixture.registry(a, tmp.dir, "work/.pi/packages.json", &.{ held_row, empty_row });
    try Fixture.registry(a, tmp.dir, "profile/packages.json", &.{personal_row});
    try Fixture.policy(a, tmp.dir, &initial);
    try Fixture.owner(a, tmp.dir, 5);
    try Fixture.write(tmp.dir, "work/.pi/SYSTEM.md", "First fictional unified system.");
    try Fixture.write(tmp.dir, binding_path, "{\"app.message.copy\":\"f6\"}");

    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.openFile;
    table.dirOpenDir = Probe.openDir;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    Probe.reset(false);
    defer Probe.reset(false);

    const resource_options: resources.Options = .{
        .trusted = true,
        .no_context_files = true,
        .no_skills = true,
        .project_package_member_filters = true,
        .project_package_palette_filters = true,
        .no_default_append_system_prompt = true,
    };
    var snapshot = try resources.Snapshot.load(gpa, io, cwd, profile, resource_options);
    defer snapshot.deinit();
    const options: theme.Snapshot.Options = .{
        .agent_dir = profile,
        .project_dir = cwd,
        .paths = &.{},
        .disabled = false,
        .package_themes = true,
        .project_package_palette_filters = true,
    };
    var themes = try theme.Snapshot.init(gpa, io, options);
    defer themes.deinit();
    defer tui_render.setPalette(.{});
    try Fixture.expectPrompt(a, &snapshot, "First fictional unified prompt.");
    try themes.registry.select("unified-project-color");
    try themes.selectExplicitCli("unified-personal-keep");
    try t.expectError(error.UnknownTheme, themes.registry.select("unified-personal-drop"));
    try t.expectError(error.UnknownTheme, themes.registry.select("unified-empty-color"));
    try t.expect(Probe.kept > 0);
    try t.expectEqual(@as(usize, 0), Probe.denied + Probe.empty_leaf);
    try t.expectEqualStrings("\x1b[38;5;27m", themes.registry.get().accent);

    // Both genuine startup projections accept the raw absolute spelling
    // without visiting the excluded personal palette.
    var raw_initial = initial;
    raw_initial[2].source = personal_row.path;
    for ([_][]const u8{ "-" ++ drop, "!./" ++ drop }) |denial| {
        var startup = raw_initial;
        startup[2].themes = &.{denial};
        try Fixture.policy(a, tmp.dir, &startup);
        Probe.reset(false);
        var raw_snapshot = try resources.Snapshot.load(gpa, io, cwd, profile, resource_options);
        defer raw_snapshot.deinit();
        var raw_themes = try theme.Snapshot.init(gpa, io, options);
        defer raw_themes.deinit();
        try Fixture.expectPrompt(a, &raw_snapshot, "First fictional unified prompt.");
        try raw_themes.registry.select("unified-personal-keep");
        try t.expectError(error.UnknownTheme, raw_themes.registry.select("unified-personal-drop"));
        try t.expectEqualStrings("\x1b[38;5;27m", raw_themes.registry.get().accent);
        try t.expect(Probe.kept > 0);
        try t.expectEqual(@as(usize, 0), Probe.denied + Probe.empty_leaf + Probe.unselected + Probe.denied_prompt);
    }
    try Fixture.policy(a, tmp.dir, &raw_initial);

    var presentation = try settings_mod.LocalPresentation.stage(gpa, io, profile);
    const binding_source: keys.Source = .{ .profile = key_path };
    var bindings = try binding_source.load(gpa, io);
    var sess = try session_mod.Session.init(gpa, "m04-unified-resource-reload", cwd);
    defer sess.deinit();
    var model: ?[]const u8 = null;
    var provider: ?[]const u8 = null;
    var model_owned = false;
    var owned_system: ?[]u8 = try snapshot.systemPrompt(gpa, null);
    defer if (owned_system) |value| gpa.free(value);
    var owned_context: ?[]u8 = try gpa.dupe(u8, snapshot.context_prompt);
    defer if (owned_context) |value| gpa.free(value);
    var cfg = @import("../agent/loop.zig").AgentConfig{ .system_prompt = owned_system.?, .context_prompt = owned_context.? };
    var live: LiveState = .{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .agent_dir = profile,
        .trust_project = true,
        .snapshot = &snapshot,
        .agent_cfg = &cfg,
        .owned_system = &owned_system,
        .owned_context = &owned_context,
        .model_display = &model,
        .model_display_owned = &model_owned,
    };
    const ctx: SlashContext = .{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .sess = &sess,
        .session_dir = null,
        .agent_dir = profile,
        .model = &model,
        .provider = &provider,
        .settings_text = "",
        .live = &live,
        .themes = &themes,
        .local_presentation = &presentation,
        .local_fullscreen = true,
        .bindings = &bindings,
        .keybindings_source = binding_source,
    };
    const old_commands = snapshot.commands.ptr;
    const old_system = cfg.system_prompt.ptr;
    const old_context = cfg.context_prompt.ptr;
    const old_arena = themes.arena;
    const old_presentation = presentation;
    const old_bindings = bindings;

    try Fixture.projectFiles(a, tmp.dir, held, held_row.name, 77, "Fresh fictional unified prompt.");
    try Fixture.write(tmp.dir, "work/.pi/SYSTEM.md", "Fresh fictional unified system.");
    try Fixture.owner(a, tmp.dir, 9);
    try Fixture.write(tmp.dir, binding_path, "{\"app.message.copy\":\"ctrl+x\"}");

    for ([_]bool{ true, false }) |ambiguous| {
        var policy = initial;
        if (ambiguous) {
            try Fixture.registry(a, tmp.dir, "work/.pi/packages.json", &.{ held_row, empty_row, legacy_row });
        } else {
            try Fixture.registry(a, tmp.dir, "work/.pi/packages.json", &.{ held_row, empty_row });
            policy[2].themes = &.{"-palettes/unadmitted.json"};
        }
        try Fixture.policy(a, tmp.dir, &policy);
        Probe.reset(true);
        if (ambiguous)
            try t.expectError(error.AmbiguousProjectPackageMemberSource, handle(ctx, "/reload"))
        else
            try t.expectError(error.InvalidPackagePaletteFilter, handle(ctx, "/reload"));
        try t.expectEqual(@as(usize, 0), Probe.total);
        try t.expect(snapshot.commands.ptr == old_commands and cfg.system_prompt.ptr == old_system and cfg.context_prompt.ptr == old_context);
        try t.expect(themes.arena == old_arena);
        try t.expect(std.meta.eql(presentation, old_presentation));
        try t.expect(std.meta.eql(bindings, old_bindings));
        try Fixture.expectPrompt(a, &snapshot, "First fictional unified prompt.");
        try t.expectEqualStrings("unified-personal-keep", themes.cli_selection.?);
        try t.expectEqualStrings("unified-personal-keep", themes.registry.get().name);
        try t.expectEqualStrings("\x1b[38;5;27m", themes.registry.get().accent);
    }

    // Refused raw aliases must not touch even the synthetic package root,
    // manifest, or either member while preserving the prior live transaction.
    var invalid = raw_initial;
    invalid[2].source = unknown;
    var duplicate: [4]Selector = undefined;
    @memcpy(duplicate[0..3], &raw_initial);
    duplicate[3] = .{ .source = personal_key, .autoload = false, .themes = &.{"-" ++ keep} };
    var relative = raw_initial;
    relative[2].source = "../" ++ personal_bundle;
    var invalid_relative = raw_initial;
    invalid_relative[2].source = "./" ++ personal_bundle;
    var traversal = raw_initial;
    traversal[2].source = "../../" ++ personal_bundle;
    var bang = raw_initial;
    bang[2].themes = &.{"!" ++ unselected_palette};
    var bang_duplicate = raw_initial;
    bang_duplicate[2].themes = &.{ "!" ++ drop, "-./" ++ drop };
    var bang_duplicate_reverse = raw_initial;
    bang_duplicate_reverse[2].themes = &.{ "-" ++ drop, "!./" ++ drop };
    for ([_]struct { entries: []const Selector, failure: anyerror }{
        .{ .entries = &invalid, .failure = error.UnboundPersonalPackageDelta },
        .{ .entries = &duplicate, .failure = error.DuplicateProjectPackageMemberSource },
        .{ .entries = &relative, .failure = error.UnboundPersonalPackageDelta },
        .{ .entries = &invalid_relative, .failure = error.UnsupportedProjectPackageMemberSource },
        .{ .entries = &traversal, .failure = error.UnsupportedProjectPackageMemberSource },
        .{ .entries = &bang, .failure = error.InvalidPackagePaletteFilter },
        .{ .entries = &bang_duplicate, .failure = error.DuplicatePackagePalettePath },
        .{ .entries = &bang_duplicate_reverse, .failure = error.DuplicatePackagePalettePath },
    }) |attempt| {
        try Fixture.policy(a, tmp.dir, attempt.entries);
        Probe.reset(true);
        try t.expectError(attempt.failure, handle(ctx, "/reload"));
        try t.expectEqual(@as(usize, 0), Probe.total);
        try t.expect(snapshot.commands.ptr == old_commands and cfg.system_prompt.ptr == old_system and cfg.context_prompt.ptr == old_context);
        try t.expect(themes.arena == old_arena and std.meta.eql(presentation, old_presentation) and std.meta.eql(bindings, old_bindings));
        try Fixture.expectPrompt(a, &snapshot, "First fictional unified prompt.");
        try t.expectEqualStrings("unified-personal-keep", themes.registry.get().name);
        try t.expectEqualStrings("\x1b[38;5;27m", themes.registry.get().accent);
    }
    try Fixture.policy(a, tmp.dir, &raw_initial);
    try Fixture.write(tmp.dir, owner_path, "{\"packages\":[]}");
    Probe.reset(true);
    try t.expectError(error.UnboundPersonalPackageDelta, handle(ctx, "/reload"));
    try t.expectEqual(@as(usize, 0), Probe.total);
    try Fixture.owner(a, tmp.dir, 9);
    var disabled = personal_row;
    disabled.skills_enabled = false;
    disabled.prompts_enabled = false;
    try Fixture.registry(a, tmp.dir, "work/.pi/packages.json", &.{ held_row, empty_row, disabled });
    Probe.reset(true);
    try t.expectError(error.UnsupportedProjectPackageMemberField, handle(ctx, "/reload"));
    try t.expectEqual(@as(usize, 0), Probe.total);
    try t.expect(snapshot.commands.ptr == old_commands and cfg.system_prompt.ptr == old_system and cfg.context_prompt.ptr == old_context);
    try t.expect(themes.arena == old_arena and std.meta.eql(presentation, old_presentation) and std.meta.eql(bindings, old_bindings));
    try Fixture.registry(a, tmp.dir, "work/.pi/packages.json", &.{ held_row, empty_row });

    var exhausted = raw_initial;
    exhausted[2].themes = &.{ "-" ++ keep, "-" ++ drop };
    try Fixture.policy(a, tmp.dir, &exhausted);
    Probe.reset(false);
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try t.expectEqual(@as(usize, 0), Probe.personal + Probe.kept + Probe.denied + Probe.empty_leaf);
    try t.expect(Probe.total > 0);
    try Fixture.expectPrompt(a, &snapshot, "Fresh fictional unified prompt.");
    try t.expect(std.mem.indexOf(u8, cfg.system_prompt, "Fresh fictional unified system.") != null);
    try t.expectEqual(@as(usize, 9), presentation.autocomplete_max_visible);
    try t.expect(bindings.copiesMessage(.@"ctrl+x") and !bindings.copiesMessage(.f6));
    try t.expectEqualStrings("unified-personal-keep", themes.cli_selection.?);
    try t.expectEqualStrings("system", themes.registry.get().name);
    try t.expectError(error.UnknownTheme, themes.registry.select("unified-personal-keep"));
    try t.expectError(error.UnknownTheme, themes.registry.select("unified-personal-drop"));
    try t.expectError(error.UnknownTheme, themes.registry.select("unified-empty-color"));
    try themes.registry.select("unified-project-color");
    try t.expectEqualStrings("\x1b[38;5;77m", themes.registry.get().accent);

    exhausted[2].themes = &.{ "!./" ++ keep, "-" ++ drop };
    try Fixture.policy(a, tmp.dir, &exhausted);
    Probe.reset(false);
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try t.expectEqual(@as(usize, 0), Probe.personal + Probe.kept + Probe.denied + Probe.empty_leaf + Probe.denied_prompt + Probe.unselected);
    try t.expect(Probe.total > 0);
    try Fixture.expectPrompt(a, &snapshot, "Fresh fictional unified prompt.");
    try t.expectError(error.UnknownTheme, themes.registry.select("unified-personal-keep"));
    try t.expectError(error.UnknownTheme, themes.registry.select("unified-personal-drop"));
    try t.expectEqualStrings("system", themes.registry.get().name);

    // With only the existing palette opt-in, the same raw project settings
    // are inert. The retained personal profile list still applies unchanged.
    var inactive_options = options;
    inactive_options.project_package_palette_filters = false;
    Probe.reset(false);
    Probe.block_drop = false;
    var inactive = try theme.Snapshot.init(gpa, io, inactive_options);
    defer inactive.deinit();
    try inactive.registry.select("unified-empty-color");
    try t.expectEqualStrings("\x1b[38;5;51m", inactive.registry.get().accent);
    try inactive.registry.select("unified-personal-keep");
    try inactive.registry.select("unified-personal-drop");
    try t.expect(Probe.kept > 0 and Probe.denied > 0 and Probe.empty_leaf > 0);

    try Fixture.policy(a, tmp.dir, &raw_initial);
    const exact_policy = try tmp.dir.readFileAlloc(plain, policy_path, a, .limited(16 * 1024));
    const exact_owner = try tmp.dir.readFileAlloc(plain, owner_path, a, .limited(16 * 1024));
    const exact_project_registry = try tmp.dir.readFileAlloc(plain, "work/.pi/packages.json", a, .limited(16 * 1024));
    const exact_personal_registry = try tmp.dir.readFileAlloc(plain, "profile/packages.json", a, .limited(16 * 1024));
    Probe.reset(false);
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try t.expect(Probe.kept > 0);
    try t.expectEqual(@as(usize, 0), Probe.denied + Probe.empty_leaf);
    try Fixture.expectPrompt(a, &snapshot, "Fresh fictional unified prompt.");
    try t.expectEqualStrings("unified-personal-keep", themes.registry.get().name);
    try t.expectEqualStrings("\x1b[38;5;27m", themes.registry.get().accent);
    try t.expectError(error.UnknownTheme, themes.registry.select("unified-personal-drop"));
    try t.expectEqualStrings(exact_policy, try tmp.dir.readFileAlloc(plain, policy_path, a, .limited(16 * 1024)));
    try t.expectEqualStrings(exact_owner, try tmp.dir.readFileAlloc(plain, owner_path, a, .limited(16 * 1024)));
    try t.expectEqualStrings(exact_project_registry, try tmp.dir.readFileAlloc(plain, "work/.pi/packages.json", a, .limited(16 * 1024)));
    try t.expectEqualStrings(exact_personal_registry, try tmp.dir.readFileAlloc(plain, "profile/packages.json", a, .limited(16 * 1024)));

    // Stage an explicit personal Markdown list with the same exact held
    // identity. One bang drop in each category must survive real reload;
    // profiles never admit the third manifest-declared synthetic member.
    try Fixture.ownerWithPrompts(a, tmp.dir, 9, &.{ personal_prompt_keep, personal_prompt_drop });
    var bang_policy = raw_initial;
    bang_policy[2].prompts = &.{"!./" ++ personal_prompt_drop};
    bang_policy[2].themes = &.{"!" ++ drop};
    try Fixture.policy(a, tmp.dir, &bang_policy);
    Probe.reset(false);
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try t.expectEqual(@as(usize, 0), Probe.denied + Probe.denied_prompt + Probe.unselected + Probe.empty_leaf);
    try t.expect(Probe.kept > 0 and Probe.total > 0);
    try t.expectEqualStrings("Retained fictional personal prompt.", (try snapshot.expand(a, "/unified-personal-keep", "offline", "fixture")).?);
    try t.expect((try snapshot.expand(a, "/unified-personal-drop", "offline", "fixture")) == null);
    try t.expect((try snapshot.expand(a, "/unified-personal-unselected", "offline", "fixture")) == null);
    try t.expectEqualStrings("unified-personal-keep", themes.registry.get().name);
    try t.expectError(error.UnknownTheme, themes.registry.select("unified-personal-drop"));
    try t.expectError(error.UnknownTheme, themes.registry.select("unified-personal-unselected"));

    const bang_commands = snapshot.commands.ptr;
    const bang_system = cfg.system_prompt.ptr;
    const bang_context = cfg.context_prompt.ptr;
    const bang_arena = themes.arena;
    const bang_presentation = presentation;
    const bang_bindings = bindings;
    for ([_]struct { prompts: []const []const u8, failure: anyerror }{
        .{ .prompts = &.{"!" ++ personal_prompt_unselected}, .failure = error.InvalidPackagePromptFilter },
        .{ .prompts = &.{ "!" ++ personal_prompt_drop, "-./" ++ personal_prompt_drop }, .failure = error.DuplicatePackagePromptPath },
        .{ .prompts = &.{ "-" ++ personal_prompt_drop, "!./" ++ personal_prompt_drop }, .failure = error.DuplicatePackagePromptPath },
    }) |attempt| {
        var refused = bang_policy;
        refused[2].prompts = attempt.prompts;
        try Fixture.policy(a, tmp.dir, &refused);
        Probe.reset(true);
        try t.expectError(attempt.failure, handle(ctx, "/reload"));
        try t.expectEqual(@as(usize, 0), Probe.total);
        try t.expect(snapshot.commands.ptr == bang_commands and cfg.system_prompt.ptr == bang_system and cfg.context_prompt.ptr == bang_context);
        try t.expect(themes.arena == bang_arena and std.meta.eql(presentation, bang_presentation) and std.meta.eql(bindings, bang_bindings));
        try t.expectEqualStrings("Retained fictional personal prompt.", (try snapshot.expand(a, "/unified-personal-keep", "offline", "fixture")).?);
        try t.expectEqualStrings("unified-personal-keep", themes.registry.get().name);
        try t.expectEqualStrings("\x1b[38;5;27m", themes.registry.get().accent);
    }

    try Fixture.policy(a, tmp.dir, &bang_policy);
    const bang_settings = try tmp.dir.readFileAlloc(plain, policy_path, a, .limited(16 * 1024));
    const bang_owner = try tmp.dir.readFileAlloc(plain, owner_path, a, .limited(16 * 1024));
    Probe.reset(false);
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try t.expectEqual(@as(usize, 0), Probe.denied + Probe.denied_prompt + Probe.unselected + Probe.empty_leaf);
    try t.expectEqualStrings("Retained fictional personal prompt.", (try snapshot.expand(a, "/unified-personal-keep", "offline", "fixture")).?);
    try t.expect((try snapshot.expand(a, "/unified-personal-drop", "offline", "fixture")) == null);
    try t.expectEqualStrings("unified-personal-keep", themes.registry.get().name);
    try t.expectEqualStrings(bang_settings, try tmp.dir.readFileAlloc(plain, policy_path, a, .limited(16 * 1024)));
    try t.expectEqualStrings(bang_owner, try tmp.dir.readFileAlloc(plain, owner_path, a, .limited(16 * 1024)));
    try t.expectEqualStrings(exact_project_registry, try tmp.dir.readFileAlloc(plain, "work/.pi/packages.json", a, .limited(16 * 1024)));
    try t.expectEqualStrings(exact_personal_registry, try tmp.dir.readFileAlloc(plain, "profile/packages.json", a, .limited(16 * 1024)));

    // Both personal categories now hold two explicit wildcard matches. The
    // manifest-only unselected members still exist but remain out of scope.
    try Fixture.ownerWithMembers(a, tmp.dir, 9, &.{ personal_prompt_keep, personal_prompt_drop, personal_prompt_drop_extra }, &.{ keep, drop, drop_extra });
    var wildcard = raw_initial;
    wildcard[2].prompts = &.{"!./prompts/unified-personal-drop*.md"};
    wildcard[2].themes = &.{"!palettes/unified-drop*.json"};
    try Fixture.policy(a, tmp.dir, &wildcard);
    Probe.reset(false);
    {
        var staged_resources = try resources.Snapshot.load(gpa, io, cwd, profile, resource_options);
        defer staged_resources.deinit();
        var staged_themes = try theme.Snapshot.init(gpa, io, options);
        defer staged_themes.deinit();
        try t.expectEqualStrings("Retained fictional personal prompt.", (try staged_resources.expand(a, "/unified-personal-keep", "offline", "fixture")).?);
        try t.expect((try staged_resources.expand(a, "/unified-personal-drop", "offline", "fixture")) == null);
        try t.expect((try staged_resources.expand(a, "/unified-personal-drop-extra", "offline", "fixture")) == null);
        try staged_themes.registry.select("unified-personal-keep");
        try t.expectError(error.UnknownTheme, staged_themes.registry.select("unified-personal-drop"));
        try t.expectError(error.UnknownTheme, staged_themes.registry.select("unified-personal-drop-extra"));
        try t.expectEqual(@as(usize, 0), Probe.denied + Probe.denied_prompt + Probe.unselected + Probe.empty_leaf);
        try t.expect(Probe.kept > 0 and Probe.kept_prompt > 0);
    }
    // Palette wildcard rules remain inert without the existing project
    // filter opt-in, and only the owner typed selections become visible.
    Probe.reset(false);
    Probe.block_drop = false;
    {
        var inactive_wildcard = try theme.Snapshot.init(gpa, io, inactive_options);
        defer inactive_wildcard.deinit();
        try inactive_wildcard.registry.select("unified-personal-keep");
        try inactive_wildcard.registry.select("unified-personal-drop");
        try inactive_wildcard.registry.select("unified-personal-drop-extra");
        try t.expectError(error.UnknownTheme, inactive_wildcard.registry.select("unified-personal-unselected"));
        try t.expect(Probe.kept > 0 and Probe.denied > 0);
        try t.expectEqual(@as(usize, 0), Probe.unselected);
    }

    Probe.reset(false);
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try t.expectEqual(@as(usize, 0), Probe.denied + Probe.denied_prompt + Probe.unselected + Probe.empty_leaf);
    try t.expectEqualStrings("Retained fictional personal prompt.", (try snapshot.expand(a, "/unified-personal-keep", "offline", "fixture")).?);
    try t.expect((try snapshot.expand(a, "/unified-personal-drop-extra", "offline", "fixture")) == null);
    try t.expectEqualStrings("unified-personal-keep", themes.registry.get().name);
    try t.expectError(error.UnknownTheme, themes.registry.select("unified-personal-drop-extra"));

    const wildcard_commands = snapshot.commands.ptr;
    const wildcard_system = cfg.system_prompt.ptr;
    const wildcard_context = cfg.context_prompt.ptr;
    const wildcard_arena = themes.arena;
    const wildcard_presentation = presentation;
    const wildcard_bindings = bindings;
    for ([_]struct { prompts: ?[]const []const u8 = null, palettes: ?[]const []const u8 = null, failure: anyerror }{
        .{ .prompts = &.{"!prompts/unified-personal-unselected*.md"}, .failure = error.InvalidPackagePromptFilter },
        .{ .prompts = &.{ "!prompts/unified-personal-drop*.md", "-./" ++ personal_prompt_drop }, .failure = error.DuplicatePackagePromptPath },
        .{ .prompts = &.{ "-" ++ personal_prompt_drop_extra, "!./prompts/unified-personal-drop*.md" }, .failure = error.DuplicatePackagePromptPath },
        .{ .palettes = &.{"!palettes/unified-unselected*.json"}, .failure = error.InvalidPackagePaletteFilter },
        .{ .palettes = &.{"!PALETTES/unified-drop*.json"}, .failure = error.InvalidPackagePaletteFilter },
        .{ .palettes = &.{"!palettes/**.json"}, .failure = error.InvalidPackagePalettePath },
        .{ .palettes = &.{ "!palettes/unified-drop*.json", "-./" ++ drop }, .failure = error.DuplicatePackagePalettePath },
        .{ .palettes = &.{ "-" ++ drop_extra, "!./palettes/unified-drop*.json" }, .failure = error.DuplicatePackagePalettePath },
        .{ .palettes = &.{ "!palettes/unified-drop*.json", "!palettes/*extra.json" }, .failure = error.DuplicatePackagePalettePath },
    }) |attempt| {
        var refused = wildcard;
        if (attempt.prompts) |members| refused[2].prompts = members;
        if (attempt.palettes) |members| refused[2].themes = members;
        try Fixture.policy(a, tmp.dir, &refused);
        Probe.reset(true);
        try t.expectError(attempt.failure, handle(ctx, "/reload"));
        try t.expectEqual(@as(usize, 0), Probe.total);
        try t.expect(snapshot.commands.ptr == wildcard_commands and cfg.system_prompt.ptr == wildcard_system and cfg.context_prompt.ptr == wildcard_context);
        try t.expect(themes.arena == wildcard_arena and std.meta.eql(presentation, wildcard_presentation) and std.meta.eql(bindings, wildcard_bindings));
        try t.expectEqualStrings("Retained fictional personal prompt.", (try snapshot.expand(a, "/unified-personal-keep", "offline", "fixture")).?);
        try t.expectEqualStrings("unified-personal-keep", themes.registry.get().name);
        try t.expectEqualStrings("\x1b[38;5;27m", themes.registry.get().accent);
    }

    var wildcard_exhausted = wildcard;
    wildcard_exhausted[2].prompts = &.{"!prompts/*.md"};
    wildcard_exhausted[2].themes = &.{"!./palettes/*.json"};
    try Fixture.policy(a, tmp.dir, &wildcard_exhausted);
    Probe.reset(false);
    Probe.block_keep = true;
    {
        // Palette exhaustion is counted by matched members, not patterns.
        // The missing source consumes no palette-root or member probes.
        var exhausted_themes = try theme.Snapshot.init(gpa, io, options);
        defer exhausted_themes.deinit();
        try t.expectError(error.UnknownTheme, exhausted_themes.registry.select("unified-personal-keep"));
        try t.expectError(error.UnknownTheme, exhausted_themes.registry.select("unified-personal-drop"));
        try t.expectError(error.UnknownTheme, exhausted_themes.registry.select("unified-personal-drop-extra"));
        try t.expectEqual(@as(usize, 0), Probe.personal + Probe.kept + Probe.denied + Probe.unselected + Probe.empty_leaf);
    }
    Probe.reset(false);
    Probe.block_keep = true;
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try t.expectEqual(@as(usize, 0), Probe.kept + Probe.kept_prompt + Probe.denied + Probe.denied_prompt + Probe.unselected + Probe.empty_leaf);
    // Markdown still admits the root and validates its manifest name.
    try t.expect(Probe.personal > 0);
    try t.expect((try snapshot.expand(a, "/unified-personal-keep", "offline", "fixture")) == null);
    try t.expectError(error.UnknownTheme, themes.registry.select("unified-personal-keep"));
    try Fixture.expectPrompt(a, &snapshot, "Fresh fictional unified prompt.");

    try Fixture.policy(a, tmp.dir, &wildcard);
    const wildcard_settings = try tmp.dir.readFileAlloc(plain, policy_path, a, .limited(16 * 1024));
    const wildcard_owner = try tmp.dir.readFileAlloc(plain, owner_path, a, .limited(16 * 1024));
    Probe.reset(false);
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try t.expectEqual(@as(usize, 0), Probe.denied + Probe.denied_prompt + Probe.unselected + Probe.empty_leaf);
    try t.expectEqualStrings("Retained fictional personal prompt.", (try snapshot.expand(a, "/unified-personal-keep", "offline", "fixture")).?);
    try t.expect((try snapshot.expand(a, "/unified-personal-drop-extra", "offline", "fixture")) == null);
    try t.expectEqualStrings("unified-personal-keep", themes.registry.get().name);
    try t.expectEqualStrings(wildcard_settings, try tmp.dir.readFileAlloc(plain, policy_path, a, .limited(16 * 1024)));
    try t.expectEqualStrings(wildcard_owner, try tmp.dir.readFileAlloc(plain, owner_path, a, .limited(16 * 1024)));
    try t.expectEqualStrings(exact_project_registry, try tmp.dir.readFileAlloc(plain, "work/.pi/packages.json", a, .limited(16 * 1024)));
    try t.expectEqualStrings(exact_personal_registry, try tmp.dir.readFileAlloc(plain, "profile/packages.json", a, .limited(16 * 1024)));
}

test "installed project exact member subtraction precedes reads and reload commits atomically" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    const resources = @import("resources.zig");
    const packages = @import("packages.zig");
    const keys = @import("../tui/keys.zig");

    tui_render.setSilent(true);
    defer tui_render.setSilent(false);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const bundle = "m04-installed-subtraction";
    const root = "work/.pi/" ++ bundle;
    const skill_keep = "skills/signed-keep-skill.md";
    const skill_drop = "skills/signed-drop-skill.md";
    const prompt_keep = "prompts/signed-keep-prompt.md";
    const prompt_drop = "prompts/signed-drop-prompt.md";
    const palette_keep = "palettes/signed-keep-color.json";
    const palette_drop = "palettes/signed-drop-color.json";
    const policy_path = "work/.pi/settings.json";
    const owner_path = "profile/settings.json";
    const binding_path = "profile/keybindings.json";
    const Selector = struct {
        source: []const u8 = "./" ++ bundle,
        skills: []const []const u8,
        prompts: []const []const u8,
        themes: []const []const u8,
    };
    const Fixture = struct {
        fn write(dir: Io.Dir, path: []const u8, data: []const u8) !void {
            try dir.writeFile(t.io, .{ .sub_path = path, .data = data });
        }

        fn policy(alloc: std.mem.Allocator, dir: Io.Dir, entry: Selector) !void {
            const raw = try std.json.Stringify.valueAlloc(alloc, .{ .packages = [_]Selector{entry} }, .{});
            try write(dir, policy_path, raw);
        }

        fn hasBody(alloc: std.mem.Allocator, snap: *const resources.Snapshot, command: []const u8, expected: []const u8) !void {
            const expanded = (try snap.expand(alloc, command, "offline", "fixture")) orelse return error.TestUnexpectedResult;
            try t.expect(std.mem.indexOf(u8, expanded, expected) != null);
        }

        fn absent(snap: *const resources.Snapshot, command: []const u8) !void {
            if (std.mem.startsWith(u8, command, "/skill:")) {
                try t.expectError(error.UnknownSkill, snap.expand(t.allocator, command, "offline", "fixture"));
            } else {
                const expanded = try snap.expand(t.allocator, command, "offline", "fixture");
                defer if (expanded) |body| t.allocator.free(body);
                try t.expect(expanded == null);
            }
            for (snap.commands) |item| try t.expect(!std.mem.eql(u8, item.name, command[1..]));
        }
    };
    const Probe = struct {
        threadlocal var total: usize = 0;
        threadlocal var kept: usize = 0;
        threadlocal var denied: usize = 0;
        threadlocal var markdown_members: usize = 0;
        threadlocal var block_all = false;
        threadlocal var block_denied = false;

        fn reset(all: bool, drop: bool) void {
            total = 0;
            kept = 0;
            denied = 0;
            markdown_members = 0;
            block_all = all;
            block_denied = drop;
        }

        // The existing held Markdown and palette readers stat every named
        // member before opening it; keep the real native open backend intact.
        fn refuses(path: []const u8) bool {
            const leaf = std.fs.path.basename(path);
            const keep = std.mem.startsWith(u8, leaf, "signed-keep-");
            const drop = std.mem.startsWith(u8, leaf, "signed-drop-");
            if (keep) kept += 1;
            if (drop) denied += 1;
            if ((keep or drop) and std.mem.endsWith(u8, leaf, ".md")) markdown_members += 1;
            if (keep or drop or std.mem.eql(u8, leaf, bundle) or std.mem.eql(u8, leaf, "package.json")) {
                total += 1;
                return block_all or (drop and block_denied);
            }
            return false;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (refuses(path)) return error.AccessDenied;
            return t.io.vtable.dirStatFile(userdata, dir, path, flags);
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (refuses(path)) return error.AccessDenied;
            return t.io.vtable.dirOpenDir(userdata, dir, path, flags);
        }
    };
    try tmp.dir.createDirPath(plain, root ++ "/skills");
    try tmp.dir.createDirPath(plain, root ++ "/prompts");
    try tmp.dir.createDirPath(plain, root ++ "/palettes");
    try tmp.dir.createDirPath(plain, "profile");
    const manifest = try std.json.Stringify.valueAlloc(a, .{
        .name = "installed-subtract",
        .pi = .{
            .skills = [_][]const u8{ skill_keep, skill_drop },
            .prompts = [_][]const u8{ prompt_keep, prompt_drop },
            .themes = [_][]const u8{ palette_keep, palette_drop },
        },
    }, .{});
    try Fixture.write(tmp.dir, root ++ "/package.json", manifest);
    try Fixture.write(tmp.dir, root ++ "/" ++ skill_keep, "---\nname: signed-keep-skill\n---\nFirst fictional skill.");
    try Fixture.write(tmp.dir, root ++ "/" ++ skill_drop, "---\nname: signed-drop-skill\n---\nFictional dropped skill.");
    try Fixture.write(tmp.dir, root ++ "/" ++ prompt_keep, "First fictional prompt.");
    try Fixture.write(tmp.dir, root ++ "/" ++ prompt_drop, "Fictional dropped prompt.");
    try Fixture.write(tmp.dir, root ++ "/" ++ palette_keep, "{\"name\":\"signed-keep-color\",\"colors\":{\"accent\":42}}");
    try Fixture.write(tmp.dir, root ++ "/" ++ palette_drop, "{\"name\":\"signed-drop-color\",\"colors\":{\"accent\":44}}");
    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const key_path = try std.fs.path.join(a, &.{ profile, "keybindings.json" });
    const row: packages.Package = .{ .name = "installed-subtract", .path = try tmp.dir.realPathFileAlloc(plain, root, a) };
    const registry = try std.json.Stringify.valueAlloc(a, [_]packages.Package{row}, .{ .emit_null_optional_fields = false });
    try Fixture.write(tmp.dir, "work/.pi/packages.json", registry);
    const initial: Selector = .{ .skills = &.{ skill_keep, skill_drop }, .prompts = &.{ prompt_keep, prompt_drop }, .themes = &.{ palette_keep, palette_drop } };
    try Fixture.policy(a, tmp.dir, initial);
    try Fixture.write(tmp.dir, owner_path, "{\"autocompleteMaxVisible\":5}");
    try Fixture.write(tmp.dir, binding_path, "{\"app.message.copy\":\"f6\"}");
    try Fixture.write(tmp.dir, "work/.pi/SYSTEM.md", "First fictional signed system.");

    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenDir = Probe.openDir;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    Probe.reset(false, false);
    defer Probe.reset(false, false);
    var snapshot = try resources.Snapshot.load(gpa, io, cwd, profile, .{
        .trusted = true,
        .no_context_files = true,
        .project_package_member_filters = true,
        .project_package_palette_filters = true,
        .no_default_append_system_prompt = true,
    });
    defer snapshot.deinit();
    const options: theme.Snapshot.Options = .{
        .agent_dir = profile,
        .project_dir = cwd,
        .paths = &.{},
        .disabled = false,
        .package_themes = true,
        .project_package_palette_filters = true,
    };
    var themes = try theme.Snapshot.init(gpa, io, options);
    defer themes.deinit();
    defer tui_render.setPalette(.{});
    try Fixture.hasBody(a, &snapshot, "/skill:signed-drop-skill", "Fictional dropped skill.");
    try Fixture.hasBody(a, &snapshot, "/signed-drop-prompt", "Fictional dropped prompt.");
    try themes.registry.select("signed-drop-color");
    try themes.selectExplicitCli("signed-keep-color");
    try t.expect(Probe.kept >= 3 and Probe.denied >= 3);
    try t.expectEqualStrings("\x1b[38;5;42m", themes.registry.get().accent);

    const retained: Selector = .{
        .skills = &.{ skill_keep, skill_drop, "-./" ++ skill_drop },
        .prompts = &.{ prompt_keep, prompt_drop, "-" ++ prompt_drop },
        .themes = &.{ palette_keep, palette_drop, "-./" ++ palette_drop },
    };
    const reversed: Selector = .{
        .skills = &.{ "-./" ++ skill_drop, skill_keep, skill_drop },
        .prompts = &.{ "-" ++ prompt_drop, prompt_keep, prompt_drop },
        .themes = &.{ "-./" ++ palette_drop, palette_keep, palette_drop },
    };
    // Signed selection is also valid on a fresh startup, not just reload.
    try Fixture.policy(a, tmp.dir, retained);
    Probe.reset(false, true);
    {
        var signed_snapshot = try resources.Snapshot.load(gpa, io, cwd, profile, snapshot.opts);
        defer signed_snapshot.deinit();
        var signed_themes = try theme.Snapshot.init(gpa, io, options);
        defer signed_themes.deinit();
        try Fixture.hasBody(a, &signed_snapshot, "/skill:signed-keep-skill", "First fictional skill.");
        try Fixture.hasBody(a, &signed_snapshot, "/signed-keep-prompt", "First fictional prompt.");
        try Fixture.absent(&signed_snapshot, "/skill:signed-drop-skill");
        try Fixture.absent(&signed_snapshot, "/signed-drop-prompt");
        try signed_themes.registry.select("signed-keep-color");
        try t.expectError(error.UnknownTheme, signed_themes.registry.select("signed-drop-color"));
        try t.expect(Probe.kept >= 3);
        try t.expectEqual(@as(usize, 0), Probe.denied);
    }
    try Fixture.policy(a, tmp.dir, initial);

    var presentation = try settings_mod.LocalPresentation.stage(gpa, io, profile);
    const binding_source: keys.Source = .{ .profile = key_path };
    var bindings = try binding_source.load(gpa, io);
    var sess = try session_mod.Session.init(gpa, "installed-subtraction-reload", cwd);
    defer sess.deinit();
    var model: ?[]const u8 = null;
    var provider: ?[]const u8 = null;
    var model_owned = false;
    var owned_system: ?[]u8 = try snapshot.systemPrompt(gpa, null);
    defer if (owned_system) |value| gpa.free(value);
    var owned_context: ?[]u8 = try gpa.dupe(u8, snapshot.context_prompt);
    defer if (owned_context) |value| gpa.free(value);
    var cfg = @import("../agent/loop.zig").AgentConfig{ .system_prompt = owned_system.?, .context_prompt = owned_context.? };
    var live: LiveState = .{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .agent_dir = profile,
        .trust_project = true,
        .snapshot = &snapshot,
        .agent_cfg = &cfg,
        .owned_system = &owned_system,
        .owned_context = &owned_context,
        .model_display = &model,
        .model_display_owned = &model_owned,
    };
    const ctx: SlashContext = .{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .sess = &sess,
        .session_dir = null,
        .agent_dir = profile,
        .model = &model,
        .provider = &provider,
        .settings_text = "",
        .live = &live,
        .themes = &themes,
        .local_presentation = &presentation,
        .local_fullscreen = true,
        .bindings = &bindings,
        .keybindings_source = binding_source,
    };
    try Fixture.write(tmp.dir, root ++ "/" ++ skill_keep, "---\nname: signed-keep-skill\n---\nFresh fictional skill.");
    try Fixture.write(tmp.dir, root ++ "/" ++ prompt_keep, "Fresh fictional prompt.");
    try Fixture.write(tmp.dir, root ++ "/" ++ palette_keep, "{\"name\":\"signed-keep-color\",\"colors\":{\"accent\":77}}");
    for ([_][]const u8{ skill_drop, prompt_drop, palette_drop }) |leaf| {
        try Fixture.write(tmp.dir, try std.fmt.allocPrint(a, "{s}/{s}", .{ root, leaf }), "\xff");
    }
    try Fixture.write(tmp.dir, owner_path, "{\"autocompleteMaxVisible\":9}");
    try Fixture.write(tmp.dir, binding_path, "{\"app.message.copy\":\"ctrl+x\"}");
    try Fixture.write(tmp.dir, "work/.pi/SYSTEM.md", "Fresh fictional signed system.");
    for ([_]Selector{ retained, reversed }) |requested| {
        try Fixture.policy(a, tmp.dir, requested);
        Probe.reset(false, true);
        try t.expectEqual(.handled, try handle(ctx, "/reload"));
        try t.expect(Probe.kept >= 3 and Probe.total > 0);
        try t.expectEqual(@as(usize, 0), Probe.denied);
        try Fixture.hasBody(a, &snapshot, "/skill:signed-keep-skill", "Fresh fictional skill.");
        try Fixture.hasBody(a, &snapshot, "/signed-keep-prompt", "Fresh fictional prompt.");
        try Fixture.absent(&snapshot, "/skill:signed-drop-skill");
        try Fixture.absent(&snapshot, "/signed-drop-prompt");
        try t.expectError(error.UnknownTheme, themes.registry.select("signed-drop-color"));
        try t.expectEqualStrings("signed-keep-color", themes.cli_selection.?);
        try t.expectEqualStrings("signed-keep-color", themes.registry.get().name);
        try t.expectEqualStrings("\x1b[38;5;77m", themes.registry.get().accent);
        try t.expect(std.mem.indexOf(u8, cfg.system_prompt, "Fresh fictional signed system.") != null);
        try t.expectEqual(@as(usize, 9), presentation.autocomplete_max_visible);
        try t.expect(bindings.copiesMessage(.@"ctrl+x") and !bindings.copiesMessage(.f6));
    }
    const last = .{
        .commands = snapshot.commands.ptr,
        .system = cfg.system_prompt.ptr,
        .context = cfg.context_prompt.ptr,
        .arena = themes.arena,
        .presentation = presentation,
        .bindings = bindings,
    };
    try Fixture.write(tmp.dir, owner_path, "{\"autocompleteMaxVisible\":11}");
    try Fixture.write(tmp.dir, binding_path, "{\"app.message.copy\":\"f6\"}");
    try Fixture.write(tmp.dir, "work/.pi/SYSTEM.md", "Next fictional signed system.");
    const InvalidArm = enum { skill_unmatched, skill_malformed, prompt_unmatched, prompt_malformed, palette_unmatched, palette_malformed };
    for (std.meta.tags(InvalidArm)) |arm| {
        var requested = retained;
        const failure: anyerror = switch (arm) {
            .skill_unmatched => blk: {
                requested.skills = &.{ skill_keep, "-skills/not-listed.md" };
                break :blk error.InvalidPackageSkillFilter;
            },
            .skill_malformed => blk: {
                requested.skills = &.{ skill_keep, "-../skills/not-listed.md" };
                break :blk error.InvalidPackageSkillPath;
            },
            .prompt_unmatched => blk: {
                requested.prompts = &.{ prompt_keep, "-prompts/not-listed.md" };
                break :blk error.InvalidPackagePromptFilter;
            },
            .prompt_malformed => blk: {
                requested.prompts = &.{ prompt_keep, "-prompts/*.md" };
                break :blk error.InvalidPackagePromptPath;
            },
            .palette_unmatched => blk: {
                requested.themes = &.{ palette_keep, "-palettes/not-listed.json" };
                break :blk error.InvalidPackagePaletteFilter;
            },
            .palette_malformed => blk: {
                requested.themes = &.{ palette_keep, "-../palettes/not-listed.json" };
                break :blk error.InvalidPackagePalettePath;
            },
        };
        try Fixture.policy(a, tmp.dir, requested);
        Probe.reset(true, true);
        try t.expectError(failure, handle(ctx, "/reload"));
        try t.expectEqual(@as(usize, 0), Probe.total);
        try t.expect(snapshot.commands.ptr == last.commands and cfg.system_prompt.ptr == last.system and cfg.context_prompt.ptr == last.context);
        try t.expect(themes.arena == last.arena);
        try t.expect(std.meta.eql(presentation, last.presentation) and std.meta.eql(bindings, last.bindings));
        try Fixture.hasBody(a, &snapshot, "/signed-keep-prompt", "Fresh fictional prompt.");
        try Fixture.hasBody(a, &snapshot, "/skill:signed-keep-skill", "Fresh fictional skill.");
        try t.expectEqualStrings("signed-keep-color", themes.registry.get().name);
        try t.expectEqualStrings("\x1b[38;5;77m", themes.registry.get().accent);
    }
    const exhausted: Selector = .{
        .skills = &.{ skill_keep, "-" ++ skill_keep },
        .prompts = &.{ "-./" ++ prompt_keep, prompt_keep },
        .themes = &.{ palette_keep, "-" ++ palette_keep },
    };
    try Fixture.policy(a, tmp.dir, exhausted);
    Probe.reset(true, true);
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try t.expectEqual(@as(usize, 0), Probe.total);
    try Fixture.absent(&snapshot, "/skill:signed-keep-skill");
    try Fixture.absent(&snapshot, "/signed-keep-prompt");
    try t.expectError(error.UnknownTheme, themes.registry.select("signed-keep-color"));
    try t.expectEqualStrings("signed-keep-color", themes.cli_selection.?);
    try t.expectEqualStrings("system", themes.registry.get().name);
    try t.expect(std.mem.indexOf(u8, cfg.system_prompt, "Next fictional signed system.") != null);
    try t.expectEqual(@as(usize, 11), presentation.autocomplete_max_visible);
    try t.expect(bindings.copiesMessage(.f6) and !bindings.copiesMessage(.@"ctrl+x"));

    // The palette-only stage must enforce its own exact subtraction before
    // package access when both Markdown categories are disabled.
    var no_markdown = snapshot.opts;
    no_markdown.no_skills = true;
    no_markdown.no_prompt_templates = true;
    var empty = try resources.Snapshot.load(gpa, io, cwd, profile, no_markdown);
    defer empty.deinit();
    try t.expectEqual(@as(usize, 0), empty.commands.len);
    live.snapshot = &empty;
    try Fixture.policy(a, tmp.dir, retained);
    Probe.reset(false, true);
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try t.expect(Probe.kept > 0);
    try t.expectEqual(@as(usize, 0), Probe.denied + Probe.markdown_members);
    try t.expectEqual(@as(usize, 0), empty.commands.len);
    try t.expectEqualStrings("signed-keep-color", themes.registry.get().name);
    try t.expectEqualStrings("\x1b[38;5;77m", themes.registry.get().accent);
    const palette_last = .{ .commands = empty.commands.ptr, .system = cfg.system_prompt.ptr, .context = cfg.context_prompt.ptr, .arena = themes.arena, .presentation = presentation, .bindings = bindings };
    var invalid_palette = exhausted;
    invalid_palette.themes = &.{ palette_keep, "-palettes/not-listed.json" };
    try Fixture.policy(a, tmp.dir, invalid_palette);
    Probe.reset(true, true);
    try t.expectError(error.InvalidPackagePaletteFilter, handle(ctx, "/reload"));
    try t.expectEqual(@as(usize, 0), Probe.total);
    try t.expect(empty.commands.ptr == palette_last.commands and cfg.system_prompt.ptr == palette_last.system and cfg.context_prompt.ptr == palette_last.context);
    try t.expect(themes.arena == palette_last.arena);
    try t.expect(std.meta.eql(presentation, palette_last.presentation) and std.meta.eql(bindings, palette_last.bindings));
    try t.expectEqualStrings("signed-keep-color", themes.registry.get().name);
    try t.expectEqualStrings("\x1b[38;5;77m", themes.registry.get().accent);
}

test "held registered literal bang file exclusions precede package probes across reload" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    const resources = @import("resources.zig");
    const packages = @import("packages.zig");
    const keys = @import("../tui/keys.zig");

    tui_render.setSilent(true);
    defer tui_render.setSilent(false);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const bundle = "m04-held-literal-bang";
    const root = "work/.pi/" ++ bundle;
    const skill_keep = "skills/bang-keep-skill.md";
    const skill_drop = "skills/bang-drop-skill.md";
    const prompt_keep = "prompts/bang-keep-prompt.md";
    const prompt_drop = "prompts/bang-drop-prompt.md";
    const palette_keep = "palettes/bang-keep-color.json";
    const palette_drop = "palettes/bang-drop-color.json";
    const policy_path = "work/.pi/settings.json";
    const owner_path = "profile/settings.json";
    const binding_path = "profile/keybindings.json";
    const Selector = struct {
        source: []const u8 = "./" ++ bundle,
        skills: []const []const u8,
        prompts: []const []const u8,
        themes: []const []const u8,
    };
    const Fixture = struct {
        fn write(dir: Io.Dir, path: []const u8, data: []const u8) !void {
            try dir.writeFile(t.io, .{ .sub_path = path, .data = data });
        }

        fn policy(alloc: std.mem.Allocator, dir: Io.Dir, entry: Selector) !void {
            const raw = try std.json.Stringify.valueAlloc(alloc, .{ .packages = [_]Selector{entry} }, .{});
            try write(dir, policy_path, raw);
        }

        fn hasBody(alloc: std.mem.Allocator, snap: *const resources.Snapshot, command: []const u8, expected: []const u8) !void {
            const expanded = (try snap.expand(alloc, command, "offline", "fixture")) orelse return error.TestUnexpectedResult;
            try t.expect(std.mem.indexOf(u8, expanded, expected) != null);
        }

        fn absent(snap: *const resources.Snapshot, command: []const u8) !void {
            if (std.mem.startsWith(u8, command, "/skill:")) {
                try t.expectError(error.UnknownSkill, snap.expand(t.allocator, command, "offline", "fixture"));
            } else {
                const expanded = try snap.expand(t.allocator, command, "offline", "fixture");
                defer if (expanded) |body| t.allocator.free(body);
                try t.expect(expanded == null);
            }
            for (snap.commands) |item| try t.expect(!std.mem.eql(u8, item.name, command[1..]));
        }
    };
    const Probe = struct {
        threadlocal var total: usize = 0;
        threadlocal var kept: usize = 0;
        threadlocal var denied: usize = 0;
        threadlocal var markdown_members: usize = 0;
        threadlocal var block_all = false;
        threadlocal var block_denied = false;

        fn reset(all: bool, drop: bool) void {
            total = 0;
            kept = 0;
            denied = 0;
            markdown_members = 0;
            block_all = all;
            block_denied = drop;
        }

        // The existing held Markdown and palette readers stat every named
        // member before opening it; keep the real native open backend intact.
        fn refuses(path: []const u8) bool {
            const leaf = std.fs.path.basename(path);
            const keep = std.mem.startsWith(u8, leaf, "bang-keep-");
            const drop = std.mem.startsWith(u8, leaf, "bang-drop-");
            if (keep) kept += 1;
            if (drop) denied += 1;
            if ((keep or drop) and std.mem.endsWith(u8, leaf, ".md")) markdown_members += 1;
            if (keep or drop or std.mem.eql(u8, leaf, bundle) or std.mem.eql(u8, leaf, "package.json")) {
                total += 1;
                return block_all or (drop and block_denied);
            }
            return false;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (refuses(path)) return error.AccessDenied;
            return t.io.vtable.dirStatFile(userdata, dir, path, flags);
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (refuses(path)) return error.AccessDenied;
            return t.io.vtable.dirOpenDir(userdata, dir, path, flags);
        }
    };
    try tmp.dir.createDirPath(plain, root ++ "/skills");
    try tmp.dir.createDirPath(plain, root ++ "/prompts");
    try tmp.dir.createDirPath(plain, root ++ "/palettes");
    try tmp.dir.createDirPath(plain, "profile");
    const manifest = try std.json.Stringify.valueAlloc(a, .{
        .name = "installed-literal-bang",
        .pi = .{
            .skills = [_][]const u8{ skill_keep, skill_drop },
            .prompts = [_][]const u8{ prompt_keep, prompt_drop },
            .themes = [_][]const u8{ palette_keep, palette_drop },
        },
    }, .{});
    try Fixture.write(tmp.dir, root ++ "/package.json", manifest);
    try Fixture.write(tmp.dir, root ++ "/" ++ skill_keep, "---\nname: bang-keep-skill\n---\nFirst fictional skill.");
    try Fixture.write(tmp.dir, root ++ "/" ++ skill_drop, "\xff");
    try Fixture.write(tmp.dir, root ++ "/" ++ prompt_keep, "First fictional prompt.");
    try Fixture.write(tmp.dir, root ++ "/" ++ prompt_drop, "\xff");
    try Fixture.write(tmp.dir, root ++ "/" ++ palette_keep, "{\"name\":\"bang-keep-color\",\"colors\":{\"accent\":42}}");
    try Fixture.write(tmp.dir, root ++ "/" ++ palette_drop, "\xff");
    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const key_path = try std.fs.path.join(a, &.{ profile, "keybindings.json" });
    const row: packages.Package = .{ .name = "installed-literal-bang", .path = try tmp.dir.realPathFileAlloc(plain, root, a) };
    const registry = try std.json.Stringify.valueAlloc(a, [_]packages.Package{row}, .{ .emit_null_optional_fields = false });
    try Fixture.write(tmp.dir, "work/.pi/packages.json", registry);
    const retained: Selector = .{
        .skills = &.{ skill_keep, skill_drop, "!" ++ skill_drop },
        .prompts = &.{ prompt_keep, prompt_drop, "!" ++ prompt_drop },
        .themes = &.{ palette_keep, palette_drop, "!" ++ palette_drop },
    };
    const reversed: Selector = .{
        .skills = &.{ "!" ++ skill_drop, skill_keep, skill_drop },
        .prompts = &.{ "!" ++ prompt_drop, prompt_keep, prompt_drop },
        .themes = &.{ "!" ++ palette_drop, palette_keep, palette_drop },
    };
    try Fixture.policy(a, tmp.dir, retained);
    try Fixture.write(tmp.dir, owner_path, "{\"autocompleteMaxVisible\":5}");
    try Fixture.write(tmp.dir, binding_path, "{\"app.message.copy\":\"f6\"}");
    try Fixture.write(tmp.dir, "work/.pi/SYSTEM.md", "First fictional signed system.");

    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenDir = Probe.openDir;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    Probe.reset(false, true);
    defer Probe.reset(false, false);
    var snapshot = try resources.Snapshot.load(gpa, io, cwd, profile, .{
        .trusted = true,
        .no_context_files = true,
        .project_package_member_filters = true,
        .project_package_palette_filters = true,
        .no_default_append_system_prompt = true,
    });
    defer snapshot.deinit();
    const options: theme.Snapshot.Options = .{
        .agent_dir = profile,
        .project_dir = cwd,
        .paths = &.{},
        .disabled = false,
        .package_themes = true,
        .project_package_palette_filters = true,
    };
    var themes = try theme.Snapshot.init(gpa, io, options);
    defer themes.deinit();
    defer tui_render.setPalette(.{});
    try Fixture.hasBody(a, &snapshot, "/skill:bang-keep-skill", "First fictional skill.");
    try Fixture.hasBody(a, &snapshot, "/bang-keep-prompt", "First fictional prompt.");
    try Fixture.absent(&snapshot, "/skill:bang-drop-skill");
    try Fixture.absent(&snapshot, "/bang-drop-prompt");
    try t.expectError(error.UnknownTheme, themes.registry.select("bang-drop-color"));
    try themes.selectExplicitCli("bang-keep-color");
    try t.expect(Probe.kept >= 3 and Probe.total > 0);
    try t.expectEqual(@as(usize, 0), Probe.denied);
    try t.expectEqualStrings("\x1b[38;5;42m", themes.registry.get().accent);

    // The same settings grant no project resource access without trust.
    {
        var untrusted_opts = snapshot.opts;
        untrusted_opts.trusted = false;
        var untrusted_theme_opts = options;
        untrusted_theme_opts.project_dir = null;
        Probe.reset(true, true);
        var untrusted_snapshot = try resources.Snapshot.load(gpa, io, cwd, profile, untrusted_opts);
        defer untrusted_snapshot.deinit();
        var untrusted_themes = try theme.Snapshot.init(gpa, io, untrusted_theme_opts);
        defer untrusted_themes.deinit();
        try Fixture.absent(&untrusted_snapshot, "/skill:bang-keep-skill");
        try Fixture.absent(&untrusted_snapshot, "/bang-keep-prompt");
        try t.expectError(error.UnknownTheme, untrusted_themes.registry.select("bang-keep-color"));
        try t.expectEqual(@as(usize, 0), Probe.total);
    }

    var presentation = try settings_mod.LocalPresentation.stage(gpa, io, profile);
    const binding_source: keys.Source = .{ .profile = key_path };
    var bindings = try binding_source.load(gpa, io);
    var sess = try session_mod.Session.init(gpa, "installed-literal-bang-reload", cwd);
    defer sess.deinit();
    var model: ?[]const u8 = null;
    var provider: ?[]const u8 = null;
    var model_owned = false;
    var owned_system: ?[]u8 = try snapshot.systemPrompt(gpa, null);
    defer if (owned_system) |value| gpa.free(value);
    var owned_context: ?[]u8 = try gpa.dupe(u8, snapshot.context_prompt);
    defer if (owned_context) |value| gpa.free(value);
    var cfg = @import("../agent/loop.zig").AgentConfig{ .system_prompt = owned_system.?, .context_prompt = owned_context.? };
    var live: LiveState = .{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .agent_dir = profile,
        .trust_project = true,
        .snapshot = &snapshot,
        .agent_cfg = &cfg,
        .owned_system = &owned_system,
        .owned_context = &owned_context,
        .model_display = &model,
        .model_display_owned = &model_owned,
    };
    const ctx: SlashContext = .{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .sess = &sess,
        .session_dir = null,
        .agent_dir = profile,
        .model = &model,
        .provider = &provider,
        .settings_text = "",
        .live = &live,
        .themes = &themes,
        .local_presentation = &presentation,
        .local_fullscreen = true,
        .bindings = &bindings,
        .keybindings_source = binding_source,
    };
    try Fixture.write(tmp.dir, root ++ "/" ++ skill_keep, "---\nname: bang-keep-skill\n---\nFresh fictional skill.");
    try Fixture.write(tmp.dir, root ++ "/" ++ prompt_keep, "Fresh fictional prompt.");
    try Fixture.write(tmp.dir, root ++ "/" ++ palette_keep, "{\"name\":\"bang-keep-color\",\"colors\":{\"accent\":77}}");
    try Fixture.write(tmp.dir, owner_path, "{\"autocompleteMaxVisible\":9}");
    try Fixture.write(tmp.dir, binding_path, "{\"app.message.copy\":\"ctrl+x\"}");
    try Fixture.write(tmp.dir, "work/.pi/SYSTEM.md", "Fresh fictional signed system.");
    for ([_]Selector{ retained, reversed }) |requested| {
        try Fixture.policy(a, tmp.dir, requested);
        Probe.reset(false, true);
        try t.expectEqual(.handled, try handle(ctx, "/reload"));
        try t.expect(Probe.kept >= 3 and Probe.total > 0);
        try t.expectEqual(@as(usize, 0), Probe.denied);
        try Fixture.hasBody(a, &snapshot, "/skill:bang-keep-skill", "Fresh fictional skill.");
        try Fixture.hasBody(a, &snapshot, "/bang-keep-prompt", "Fresh fictional prompt.");
        try Fixture.absent(&snapshot, "/skill:bang-drop-skill");
        try Fixture.absent(&snapshot, "/bang-drop-prompt");
        try t.expectError(error.UnknownTheme, themes.registry.select("bang-drop-color"));
        try t.expectEqualStrings("bang-keep-color", themes.cli_selection.?);
        try t.expectEqualStrings("bang-keep-color", themes.registry.get().name);
        try t.expectEqualStrings("\x1b[38;5;77m", themes.registry.get().accent);
        try t.expect(std.mem.indexOf(u8, cfg.system_prompt, "Fresh fictional signed system.") != null);
        try t.expectEqual(@as(usize, 9), presentation.autocomplete_max_visible);
        try t.expect(bindings.copiesMessage(.@"ctrl+x") and !bindings.copiesMessage(.f6));
    }
    const last = .{
        .commands = snapshot.commands.ptr,
        .system = cfg.system_prompt.ptr,
        .context = cfg.context_prompt.ptr,
        .arena = themes.arena,
        .presentation = presentation,
        .bindings = bindings,
    };
    try Fixture.write(tmp.dir, owner_path, "{\"autocompleteMaxVisible\":11}");
    try Fixture.write(tmp.dir, binding_path, "{\"app.message.copy\":\"f6\"}");
    try Fixture.write(tmp.dir, "work/.pi/SYSTEM.md", "Next fictional signed system.");
    const InvalidArm = enum { skill_unmatched, skill_malformed, skill_parent, prompt_unmatched, prompt_malformed, prompt_basename, prompt_alias, prompt_standalone, prompt_duplicate, palette_unmatched, palette_malformed, palette_duplicate };
    for (std.meta.tags(InvalidArm)) |arm| {
        var requested = retained;
        const failure: anyerror = switch (arm) {
            .skill_unmatched => blk: {
                requested.skills = &.{ skill_keep, "!skills/not-listed.md" };
                break :blk error.InvalidPackageSkillFilter;
            },
            .skill_malformed => blk: {
                requested.skills = &.{ skill_keep, "!../skills/not-listed.md" };
                break :blk error.InvalidPackageSkillPath;
            },
            .skill_parent => blk: {
                requested.skills = &.{ skill_keep, "!skills" };
                break :blk error.InvalidPackageSkillPath;
            },
            .prompt_unmatched => blk: {
                requested.prompts = &.{ prompt_keep, "!prompts/not-listed.md" };
                break :blk error.InvalidPackagePromptFilter;
            },
            .prompt_malformed => blk: {
                requested.prompts = &.{ prompt_keep, "!prompts/**/*.md" };
                break :blk error.InvalidPackagePromptPath;
            },
            .prompt_basename => blk: {
                requested.prompts = &.{ prompt_keep, "!bang-keep-prompt.md" };
                break :blk error.InvalidPackagePromptPath;
            },
            .prompt_alias => blk: {
                requested.prompts = &.{ prompt_keep, "!./" ++ prompt_keep };
                break :blk error.InvalidPackagePromptPath;
            },
            .prompt_standalone => blk: {
                requested.prompts = &.{"!" ++ prompt_keep};
                break :blk error.InvalidPackagePromptFilter;
            },
            .prompt_duplicate => blk: {
                requested.prompts = &.{ prompt_keep, "!" ++ prompt_keep, "-" ++ prompt_keep };
                break :blk error.DuplicatePackagePromptPath;
            },
            .palette_unmatched => blk: {
                requested.themes = &.{ palette_keep, "!palettes/not-listed.json" };
                break :blk error.InvalidPackagePaletteFilter;
            },
            .palette_malformed => blk: {
                requested.themes = &.{ palette_keep, "!../palettes/not-listed.json" };
                break :blk error.InvalidPackagePalettePath;
            },
            .palette_duplicate => blk: {
                requested.themes = &.{ palette_keep, "-" ++ palette_keep, "!" ++ palette_keep };
                break :blk error.DuplicatePackagePalettePath;
            },
        };
        try Fixture.policy(a, tmp.dir, requested);
        Probe.reset(true, true);
        try t.expectError(failure, handle(ctx, "/reload"));
        try t.expectEqual(@as(usize, 0), Probe.total);
        try t.expect(snapshot.commands.ptr == last.commands and cfg.system_prompt.ptr == last.system and cfg.context_prompt.ptr == last.context);
        try t.expect(themes.arena == last.arena);
        try t.expect(std.meta.eql(presentation, last.presentation) and std.meta.eql(bindings, last.bindings));
        try Fixture.hasBody(a, &snapshot, "/bang-keep-prompt", "Fresh fictional prompt.");
        try Fixture.hasBody(a, &snapshot, "/skill:bang-keep-skill", "Fresh fictional skill.");
        try t.expectEqualStrings("bang-keep-color", themes.registry.get().name);
        try t.expectEqualStrings("\x1b[38;5;77m", themes.registry.get().accent);
    }
    const exhausted: Selector = .{
        .skills = &.{ skill_keep, "!" ++ skill_keep },
        .prompts = &.{ "!" ++ prompt_keep, prompt_keep },
        .themes = &.{ palette_keep, "!" ++ palette_keep },
    };
    try Fixture.policy(a, tmp.dir, exhausted);
    Probe.reset(true, true);
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try t.expectEqual(@as(usize, 0), Probe.total);
    try Fixture.absent(&snapshot, "/skill:bang-keep-skill");
    try Fixture.absent(&snapshot, "/bang-keep-prompt");
    try t.expectError(error.UnknownTheme, themes.registry.select("bang-keep-color"));
    try t.expectEqualStrings("bang-keep-color", themes.cli_selection.?);
    try t.expectEqualStrings("system", themes.registry.get().name);
    try t.expect(std.mem.indexOf(u8, cfg.system_prompt, "Next fictional signed system.") != null);
    try t.expectEqual(@as(usize, 11), presentation.autocomplete_max_visible);
    try t.expect(bindings.copiesMessage(.f6) and !bindings.copiesMessage(.@"ctrl+x"));

    // The palette-only stage must enforce its own exact subtraction before
    // package access when both Markdown categories are disabled.
    var no_markdown = snapshot.opts;
    no_markdown.no_skills = true;
    no_markdown.no_prompt_templates = true;
    var empty = try resources.Snapshot.load(gpa, io, cwd, profile, no_markdown);
    defer empty.deinit();
    try t.expectEqual(@as(usize, 0), empty.commands.len);
    live.snapshot = &empty;
    try Fixture.policy(a, tmp.dir, retained);
    Probe.reset(false, true);
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try t.expect(Probe.kept > 0);
    try t.expectEqual(@as(usize, 0), Probe.denied + Probe.markdown_members);
    try t.expectEqual(@as(usize, 0), empty.commands.len);
    try t.expectEqualStrings("bang-keep-color", themes.registry.get().name);
    try t.expectEqualStrings("\x1b[38;5;77m", themes.registry.get().accent);
    const palette_last = .{ .commands = empty.commands.ptr, .system = cfg.system_prompt.ptr, .context = cfg.context_prompt.ptr, .arena = themes.arena, .presentation = presentation, .bindings = bindings };
    var invalid_palette = exhausted;
    invalid_palette.themes = &.{ palette_keep, "!palettes/not-listed.json" };
    try Fixture.policy(a, tmp.dir, invalid_palette);
    Probe.reset(true, true);
    try t.expectError(error.InvalidPackagePaletteFilter, handle(ctx, "/reload"));
    try t.expectEqual(@as(usize, 0), Probe.total);
    try t.expect(empty.commands.ptr == palette_last.commands and cfg.system_prompt.ptr == palette_last.system and cfg.context_prompt.ptr == palette_last.context);
    try t.expect(themes.arena == palette_last.arena);
    try t.expect(std.meta.eql(presentation, palette_last.presentation) and std.meta.eql(bindings, palette_last.bindings));
    try t.expectEqualStrings("bang-keep-color", themes.registry.get().name);
    try t.expectEqualStrings("\x1b[38;5;77m", themes.registry.get().accent);

    try Fixture.policy(a, tmp.dir, retained);
    var disabled_theme_opts = options;
    disabled_theme_opts.disabled = true;
    Probe.reset(true, true);
    var fully_disabled = try resources.Snapshot.load(gpa, io, cwd, profile, no_markdown);
    defer fully_disabled.deinit();
    var disabled_themes = try theme.Snapshot.init(gpa, io, disabled_theme_opts);
    defer disabled_themes.deinit();
    try t.expectEqual(@as(usize, 0), fully_disabled.commands.len);
    try t.expectError(error.UnknownTheme, disabled_themes.registry.select("bang-keep-color"));
    try t.expectEqual(@as(usize, 0), Probe.total);
}

test "held registered force restores keep precedence and deny unlisted members across startup and reload" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    const resources = @import("resources.zig");
    const packages = @import("packages.zig");
    const keys = @import("../tui/keys.zig");

    tui_render.setSilent(true);
    defer tui_render.setSilent(false);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();

    const bundle = "m04-held-force-restore";
    const root = "work/.pi/" ++ bundle;
    const skill_pick = "skills/restore-pick-skill.md";
    const skill_keep = "skills/restore-keep-skill.md";
    const skill_drop = "skills/restore-denied-skill.md";
    const skill_soft = "skills/restore-denied-soft-skill.md";
    const skill_other = "skills/restore-unlisted-skill.md";
    const prompt_pick = "prompts/restore-pick-prompt.md";
    const prompt_keep = "prompts/restore-keep-prompt.md";
    const prompt_drop = "prompts/restore-denied-prompt.md";
    const prompt_soft = "prompts/restore-denied-soft-prompt.md";
    const prompt_other = "prompts/restore-unlisted-prompt.md";
    const palette_pick = "palettes/restore-pick-color.json";
    const palette_keep = "palettes/restore-keep-color.json";
    const palette_drop = "palettes/restore-denied-color.json";
    const palette_soft = "palettes/restore-denied-soft-color.json";
    const palette_other = "palettes/restore-unlisted-color.json";
    const policy_path = "work/.pi/settings.json";
    const owner_path = "profile/settings.json";
    const binding_path = "profile/keybindings.json";
    const registry_path = "work/.pi/packages.json";
    const Selector = struct {
        source: []const u8 = "./" ++ bundle,
        skills: []const []const u8,
        prompts: []const []const u8,
        themes: []const []const u8,
    };
    const Fixture = struct {
        fn write(dir: Io.Dir, path: []const u8, bytes: []const u8) !void {
            try dir.writeFile(t.io, .{ .sub_path = path, .data = bytes });
        }

        fn policy(alloc: std.mem.Allocator, dir: Io.Dir, entry: Selector) !void {
            const raw = try std.json.Stringify.valueAlloc(alloc, .{ .packages = [_]Selector{entry} }, .{});
            try write(dir, policy_path, raw);
        }

        fn body(alloc: std.mem.Allocator, snap: *const resources.Snapshot, command: []const u8, expected: []const u8) !void {
            const expanded = (try snap.expand(alloc, command, "offline", "fixture")) orelse return error.TestUnexpectedResult;
            try t.expect(std.mem.indexOf(u8, expanded, expected) != null);
        }

        fn absent(snap: *const resources.Snapshot, command: []const u8) !void {
            if (std.mem.startsWith(u8, command, "/skill:")) {
                try t.expectError(error.UnknownSkill, snap.expand(t.allocator, command, "offline", "fixture"));
            } else {
                const expanded = try snap.expand(t.allocator, command, "offline", "fixture");
                defer if (expanded) |value| t.allocator.free(value);
                try t.expect(expanded == null);
            }
            for (snap.commands) |item| try t.expect(!std.mem.eql(u8, item.name, command[1..]));
        }

        fn absentDenied(snap: *const resources.Snapshot, palettes: *theme.Snapshot) !void {
            for ([_][]const u8{ "/skill:restore-denied-skill", "/skill:restore-denied-soft-skill", "/skill:restore-unlisted-skill", "/restore-denied-prompt", "/restore-denied-soft-prompt", "/restore-unlisted-prompt" }) |command|
                try absent(snap, command);
            try t.expectError(error.UnknownTheme, palettes.registry.select("restore-denied-color"));
            try t.expectError(error.UnknownTheme, palettes.registry.select("restore-denied-soft-color"));
            try t.expectError(error.UnknownTheme, palettes.registry.select("restore-unlisted-color"));
        }
    };
    const Probe = struct {
        threadlocal var block_all = false;
        threadlocal var attempted: usize = 0;
        threadlocal var keep: usize = 0;
        threadlocal var restored: usize = 0;
        threadlocal var denied: usize = 0;
        threadlocal var markdown: usize = 0;

        fn reset(all: bool) void {
            block_all = all;
            attempted = 0;
            keep = 0;
            restored = 0;
            denied = 0;
            markdown = 0;
        }

        fn refuses(path: []const u8) bool {
            const leaf = std.fs.path.basename(path);
            const retained = std.mem.startsWith(u8, leaf, "restore-keep-");
            const picked = std.mem.startsWith(u8, leaf, "restore-pick-");
            const blocked = std.mem.startsWith(u8, leaf, "restore-denied-") or std.mem.startsWith(u8, leaf, "restore-unlisted-");
            if (retained) keep += 1;
            if (picked) restored += 1;
            if (blocked) denied += 1;
            if ((retained or picked or blocked) and std.mem.endsWith(u8, leaf, ".md")) markdown += 1;
            if (retained or picked or blocked or std.mem.eql(u8, leaf, bundle) or std.mem.eql(u8, leaf, "package.json")) {
                attempted += 1;
                return block_all or blocked;
            }
            return false;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (refuses(path)) return error.AccessDenied;
            return t.io.vtable.dirStatFile(userdata, dir, path, flags);
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (refuses(path)) return error.AccessDenied;
            return t.io.vtable.dirOpenDir(userdata, dir, path, flags);
        }

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (refuses(path)) return error.AccessDenied;
            const file = try t.io.vtable.dirOpenFile(userdata, dir, path, flags);
            // The counting wrapper changes the open function pointer used by
            // the package reader to recognize Windows 0.16 Threaded handles.
            // Preserve that native no-follow handle's actual asynchronous mode
            // for the admitted fixture's manifest and palette positional reads.
            const target = @import("builtin");
            if (comptime target.os.tag == .windows and std.mem.eql(u8, target.zig_version_string, "0.16.0")) {
                const threaded = Io.Threaded.global_single_threaded.io().vtable;
                const leaf = std.fs.path.basename(path);
                if ((std.mem.eql(u8, leaf, "package.json") or
                    std.mem.eql(u8, leaf, std.fs.path.basename(palette_keep)) or
                    std.mem.eql(u8, leaf, std.fs.path.basename(palette_pick))) and
                    flags.mode == .read_only and !flags.allow_directory and !flags.follow_symlinks and flags.resolve_beneath and
                    t.io.vtable.dirOpenFile == threaded.dirOpenFile and t.io.vtable.fileReadPositional == threaded.fileReadPositional)
                {
                    var adjusted = file;
                    adjusted.flags.nonblocking = true;
                    return adjusted;
                }
            }
            return file;
        }
    };

    try tmp.dir.createDirPath(plain, root ++ "/skills");
    try tmp.dir.createDirPath(plain, root ++ "/prompts");
    try tmp.dir.createDirPath(plain, root ++ "/palettes");
    try tmp.dir.createDirPath(plain, "profile");
    const manifest = try std.json.Stringify.valueAlloc(a, .{
        .name = "installed-force-restore",
        .pi = .{
            .skills = [_][]const u8{ skill_pick, skill_keep, skill_drop, skill_soft, skill_other },
            .prompts = [_][]const u8{ prompt_pick, prompt_keep, prompt_drop, prompt_soft, prompt_other },
            .themes = [_][]const u8{ palette_pick, palette_keep, palette_drop, palette_soft, palette_other },
        },
    }, .{});
    try Fixture.write(tmp.dir, root ++ "/package.json", manifest);
    try Fixture.write(tmp.dir, root ++ "/" ++ skill_keep, "---\nname: restore-keep-skill\n---\nKeep fictional skill.");
    try Fixture.write(tmp.dir, root ++ "/" ++ skill_pick, "---\nname: restore-pick-skill\n---\nRestored fictional skill.");
    try Fixture.write(tmp.dir, root ++ "/" ++ prompt_keep, "Keep fictional prompt.");
    try Fixture.write(tmp.dir, root ++ "/" ++ prompt_pick, "Restored fictional prompt.");
    try Fixture.write(tmp.dir, root ++ "/" ++ palette_keep, "{\"name\":\"restore-keep-color\",\"colors\":{\"accent\":9}}");
    try Fixture.write(tmp.dir, root ++ "/" ++ palette_pick, "{\"name\":\"restore-pick-color\",\"colors\":{\"accent\":42}}");
    for ([_][]const u8{ skill_drop, skill_soft, skill_other, prompt_drop, prompt_soft, prompt_other, palette_drop, palette_soft, palette_other }) |leaf| {
        try Fixture.write(tmp.dir, try std.fmt.allocPrint(a, "{s}/{s}", .{ root, leaf }), "\xff");
    }
    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const key_path = try std.fs.path.join(a, &.{ profile, "keybindings.json" });
    const row: packages.Package = .{ .name = "installed-force-restore", .path = try tmp.dir.realPathFileAlloc(plain, root, a) };
    const registry = try std.json.Stringify.valueAlloc(a, [_]packages.Package{row}, .{ .emit_null_optional_fields = false });
    try Fixture.write(tmp.dir, registry_path, registry);
    const retained: Selector = .{
        .skills = &.{ skill_pick, skill_keep, skill_drop, "!" ++ skill_pick, "+" ++ skill_pick, "+" ++ skill_drop, "-" ++ skill_drop },
        .prompts = &.{ prompt_pick, prompt_keep, prompt_drop, "!" ++ prompt_pick, "+" ++ prompt_pick, "+" ++ prompt_drop, "-" ++ prompt_drop },
        .themes = &.{ palette_pick, palette_keep, palette_drop, "!" ++ palette_pick, "+" ++ palette_pick, "+" ++ palette_drop, "-" ++ palette_drop },
    };
    const reversed: Selector = .{
        .skills = &.{ "-" ++ skill_drop, "+" ++ skill_pick, skill_pick, "!" ++ skill_pick, skill_keep, "+" ++ skill_drop, skill_drop },
        .prompts = &.{ "-" ++ prompt_drop, "+" ++ prompt_pick, prompt_pick, "!" ++ prompt_pick, prompt_keep, "+" ++ prompt_drop, prompt_drop },
        .themes = &.{ "-" ++ palette_drop, "+" ++ palette_pick, palette_pick, "!" ++ palette_pick, palette_keep, "+" ++ palette_drop, palette_drop },
    };

    // The wildcard can cover several explicit positives, including one
    // that is never restored and one whose exact final exclusion wins.
    // The extra manifest-only unlisted member remains outside that universe.
    const wildcard_retained: Selector = .{
        .skills = &.{ skill_pick, skill_keep, skill_drop, skill_soft, "!skills/restore-*.md", "+" ++ skill_pick, "+" ++ skill_keep, "+" ++ skill_drop, "-" ++ skill_drop },
        .prompts = &.{ prompt_pick, prompt_keep, prompt_drop, prompt_soft, "!prompts/restore-*.md", "+" ++ prompt_pick, "+" ++ prompt_keep, "+" ++ prompt_drop, "-" ++ prompt_drop },
        .themes = &.{ palette_pick, palette_keep, palette_drop, palette_soft, "!palettes/restore-*.json", "+" ++ palette_pick, "+" ++ palette_keep, "+" ++ palette_drop, "-" ++ palette_drop },
    };
    const wildcard_reversed: Selector = .{
        .skills = &.{ "-" ++ skill_drop, "!skills/restore-*.md", "+" ++ skill_drop, skill_pick, skill_keep, "+" ++ skill_keep, skill_drop, skill_soft, "+" ++ skill_pick },
        .prompts = &.{ "-" ++ prompt_drop, "!prompts/restore-*.md", "+" ++ prompt_drop, prompt_pick, prompt_keep, "+" ++ prompt_keep, prompt_drop, prompt_soft, "+" ++ prompt_pick },
        .themes = &.{ "-" ++ palette_drop, "!palettes/restore-*.json", "+" ++ palette_drop, palette_pick, palette_keep, "+" ++ palette_keep, palette_drop, palette_soft, "+" ++ palette_pick },
    };

    try Fixture.write(tmp.dir, owner_path, "{\"autocompleteMaxVisible\":5}");
    try Fixture.write(tmp.dir, binding_path, "{\"app.message.copy\":\"f6\"}");
    try Fixture.write(tmp.dir, "work/.pi/SYSTEM.md", "Fictional first system.");
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenDir = Probe.openDir;
    table.dirOpenFile = Probe.open;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    const resource_opts: resources.Options = .{
        .trusted = true,
        .no_context_files = true,
        .project_package_member_filters = true,
        .project_package_palette_filters = true,
        .no_default_append_system_prompt = true,
    };
    const theme_opts: theme.Snapshot.Options = .{
        .agent_dir = profile,
        .project_dir = cwd,
        .paths = &.{},
        .disabled = false,
        .package_themes = true,
        .project_package_palette_filters = true,
    };
    // Even a manifest-declared file cannot be introduced by '+' without
    // the same explicit selected positive. Initial startup refuses before
    // the registered package root, manifest or any member can be probed.
    var invalid = retained;
    invalid.prompts = &.{ prompt_keep, "+" ++ prompt_other };
    try Fixture.policy(a, tmp.dir, invalid);
    Probe.reset(true);
    defer Probe.reset(false);
    try t.expectError(error.InvalidPackagePromptPath, resources.Snapshot.load(gpa, io, cwd, profile, resource_opts));
    try t.expectEqual(@as(usize, 0), Probe.attempted);
    invalid = retained;
    invalid.themes = &.{ palette_keep, "+" ++ palette_other };
    try Fixture.policy(a, tmp.dir, invalid);
    try t.expectError(error.InvalidPackagePalettePath, theme.Snapshot.init(gpa, io, theme_opts));
    try t.expectEqual(@as(usize, 0), Probe.attempted);

    invalid = wildcard_retained;
    invalid.prompts = &.{ prompt_keep, "!prompts/unmatched-*.md" };
    try Fixture.policy(a, tmp.dir, invalid);
    try t.expectError(error.InvalidPackagePromptFilter, resources.Snapshot.load(gpa, io, cwd, profile, resource_opts));
    try t.expectEqual(@as(usize, 0), Probe.attempted);
    invalid = wildcard_retained;
    invalid.themes = &.{ palette_keep, "!palettes/**/*-color.json" };
    try Fixture.policy(a, tmp.dir, invalid);
    try t.expectError(error.InvalidPackagePalettePath, theme.Snapshot.init(gpa, io, theme_opts));
    try t.expectEqual(@as(usize, 0), Probe.attempted);

    // Genuine wildcard startup uses the same ordinary held readers as
    // reload. Keep the original literal-only startup witness as well.
    {
        try Fixture.policy(a, tmp.dir, wildcard_retained);
        Probe.reset(false);
        var wildcard_snapshot = try resources.Snapshot.load(gpa, io, cwd, profile, resource_opts);
        defer wildcard_snapshot.deinit();
        var wildcard_themes = try theme.Snapshot.init(gpa, io, theme_opts);
        defer wildcard_themes.deinit();
        defer tui_render.setPalette(.{});
        try Fixture.body(a, &wildcard_snapshot, "/skill:restore-pick-skill", "Restored fictional skill.");
        try Fixture.body(a, &wildcard_snapshot, "/restore-pick-prompt", "Restored fictional prompt.");
        try Fixture.body(a, &wildcard_snapshot, "/skill:restore-keep-skill", "Keep fictional skill.");
        try Fixture.body(a, &wildcard_snapshot, "/restore-keep-prompt", "Keep fictional prompt.");
        try Fixture.absentDenied(&wildcard_snapshot, &wildcard_themes);
        try wildcard_themes.selectExplicitCli("restore-pick-color");
        try t.expectEqualStrings("\x1b[38;5;42m", wildcard_themes.registry.get().accent);
        try t.expect(Probe.restored >= 3 and Probe.keep >= 3 and Probe.attempted > 0);
        try t.expectEqual(@as(usize, 0), Probe.denied);
    }

    try Fixture.policy(a, tmp.dir, retained);
    Probe.reset(false);
    var snapshot = try resources.Snapshot.load(gpa, io, cwd, profile, resource_opts);
    defer snapshot.deinit();
    var themes = try theme.Snapshot.init(gpa, io, theme_opts);
    defer themes.deinit();
    defer tui_render.setPalette(.{});
    try Fixture.body(a, &snapshot, "/skill:restore-pick-skill", "Restored fictional skill.");
    try Fixture.body(a, &snapshot, "/restore-pick-prompt", "Restored fictional prompt.");
    try Fixture.body(a, &snapshot, "/skill:restore-keep-skill", "Keep fictional skill.");
    try Fixture.body(a, &snapshot, "/restore-keep-prompt", "Keep fictional prompt.");
    try Fixture.absentDenied(&snapshot, &themes);
    try themes.selectExplicitCli("restore-pick-color");
    try t.expectEqualStrings("\x1b[38;5;42m", themes.registry.get().accent);
    try t.expect(Probe.restored >= 3 and Probe.keep >= 3 and Probe.attempted > 0);
    try t.expectEqual(@as(usize, 0), Probe.denied);

    var presentation = try settings_mod.LocalPresentation.stage(gpa, io, profile);
    const binding_source: keys.Source = .{ .profile = key_path };
    var bindings = try binding_source.load(gpa, io);
    var sess = try session_mod.Session.init(gpa, "installed-force-restore-reload", cwd);
    defer sess.deinit();
    var model: ?[]const u8 = null;
    var provider: ?[]const u8 = null;
    var model_owned = false;
    var owned_system: ?[]u8 = try snapshot.systemPrompt(gpa, null);
    defer if (owned_system) |value| gpa.free(value);
    var owned_context: ?[]u8 = try gpa.dupe(u8, snapshot.context_prompt);
    defer if (owned_context) |value| gpa.free(value);
    var cfg = @import("../agent/loop.zig").AgentConfig{ .system_prompt = owned_system.?, .context_prompt = owned_context.? };
    var live: LiveState = .{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .agent_dir = profile,
        .trust_project = true,
        .snapshot = &snapshot,
        .agent_cfg = &cfg,
        .owned_system = &owned_system,
        .owned_context = &owned_context,
        .model_display = &model,
        .model_display_owned = &model_owned,
    };
    const ctx: SlashContext = .{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .sess = &sess,
        .session_dir = null,
        .agent_dir = profile,
        .model = &model,
        .provider = &provider,
        .settings_text = "",
        .live = &live,
        .themes = &themes,
        .local_presentation = &presentation,
        .local_fullscreen = true,
        .bindings = &bindings,
        .keybindings_source = binding_source,
    };
    try Fixture.write(tmp.dir, root ++ "/" ++ skill_pick, "---\nname: restore-pick-skill\n---\nFresh restored skill.");
    try Fixture.write(tmp.dir, root ++ "/" ++ prompt_pick, "Fresh restored prompt.");
    try Fixture.write(tmp.dir, root ++ "/" ++ palette_pick, "{\"name\":\"restore-pick-color\",\"colors\":{\"accent\":77}}");
    try Fixture.write(tmp.dir, owner_path, "{\"autocompleteMaxVisible\":9}");
    try Fixture.write(tmp.dir, binding_path, "{\"app.message.copy\":\"ctrl+x\"}");
    try Fixture.write(tmp.dir, "work/.pi/SYSTEM.md", "Fictional fresh system.");
    for ([_]Selector{ reversed, retained, wildcard_reversed, wildcard_retained }) |requested| {
        try Fixture.policy(a, tmp.dir, requested);
        Probe.reset(false);
        try t.expectEqual(.handled, try handle(ctx, "/reload"));
        try t.expect(Probe.restored >= 3 and Probe.keep >= 3);
        try t.expectEqual(@as(usize, 0), Probe.denied);
        try Fixture.body(a, &snapshot, "/skill:restore-pick-skill", "Fresh restored skill.");
        try Fixture.body(a, &snapshot, "/restore-pick-prompt", "Fresh restored prompt.");
        try Fixture.body(a, &snapshot, "/skill:restore-keep-skill", "Keep fictional skill.");
        try Fixture.body(a, &snapshot, "/restore-keep-prompt", "Keep fictional prompt.");
        try Fixture.absentDenied(&snapshot, &themes);
        try t.expectEqualStrings("restore-pick-color", themes.cli_selection.?);
        try t.expectEqualStrings("\x1b[38;5;77m", themes.registry.get().accent);
        try t.expect(std.mem.indexOf(u8, cfg.system_prompt, "Fictional fresh system.") != null);
        try t.expectEqual(@as(usize, 9), presentation.autocomplete_max_visible);
        try t.expect(bindings.copiesMessage(.@"ctrl+x") and !bindings.copiesMessage(.f6));
    }
    const last = .{ .commands = snapshot.commands.ptr, .system = cfg.system_prompt.ptr, .context = cfg.context_prompt.ptr, .arena = themes.arena, .presentation = presentation, .bindings = bindings };
    try Fixture.write(tmp.dir, owner_path, "{\"autocompleteMaxVisible\":11}");
    try Fixture.write(tmp.dir, binding_path, "{\"app.message.copy\":\"f6\"}");
    try Fixture.write(tmp.dir, "work/.pi/SYSTEM.md", "Fictional next system.");
    const InvalidArm = enum { skill_unmatched, skill_parent, prompt_unmatched, prompt_standalone, prompt_duplicate, palette_unmatched, palette_malformed, mixed_negative, wildcard_unmatched, wildcard_directory, wildcard_overlap, wildcard_literal_collision, wildcard_duplicate_force };
    for (std.meta.tags(InvalidArm)) |arm| {
        var requested = retained;
        const failure: anyerror = switch (arm) {
            .skill_unmatched => blk: {
                requested.skills = &.{ skill_keep, "+" ++ skill_other };
                break :blk error.InvalidPackageSkillPath;
            },
            .skill_parent => blk: {
                requested.skills = &.{ skill_keep, "+skills" };
                break :blk error.InvalidPackageSkillPath;
            },
            .prompt_unmatched => blk: {
                requested.prompts = &.{ prompt_keep, "+" ++ prompt_other };
                break :blk error.InvalidPackagePromptPath;
            },
            .prompt_standalone => blk: {
                requested.prompts = &.{"+" ++ prompt_keep};
                break :blk error.InvalidPackagePromptPath;
            },
            .prompt_duplicate => blk: {
                requested.prompts = &.{ prompt_keep, "+" ++ prompt_keep, "+./" ++ prompt_keep };
                break :blk error.DuplicatePackagePromptPath;
            },
            .palette_unmatched => blk: {
                requested.themes = &.{ palette_keep, "+" ++ palette_other };
                break :blk error.InvalidPackagePalettePath;
            },
            .palette_malformed => blk: {
                requested.themes = &.{ palette_keep, "+../" ++ palette_pick };
                break :blk error.InvalidPackagePalettePath;
            },
            .mixed_negative => blk: {
                requested.themes = &.{ palette_keep, "+" ++ palette_keep, "!" ++ palette_keep, "-" ++ palette_keep };
                break :blk error.DuplicatePackagePalettePath;
            },
            .wildcard_unmatched => blk: {
                requested.skills = &.{ skill_keep, "!skills/unmatched-*.md" };
                break :blk error.InvalidPackageSkillFilter;
            },
            .wildcard_directory => blk: {
                requested.prompts = &.{ prompt_keep, "!prompts/*/restore-*.md" };
                break :blk error.InvalidPackagePromptPath;
            },
            .wildcard_overlap => blk: {
                requested.themes = &.{ palette_keep, "!palettes/restore-*.json", "!palettes/*-color.json" };
                break :blk error.DuplicatePackagePalettePath;
            },
            .wildcard_literal_collision => blk: {
                requested.prompts = &.{ prompt_pick, "!prompts/restore-*.md", "!" ++ prompt_pick };
                break :blk error.DuplicatePackagePromptPath;
            },
            .wildcard_duplicate_force => blk: {
                requested.themes = &.{ palette_drop, "!palettes/restore-*.json", "+" ++ palette_drop, "-" ++ palette_drop, "-" ++ palette_drop };
                break :blk error.DuplicatePackagePalettePath;
            },
        };
        try Fixture.policy(a, tmp.dir, requested);
        Probe.reset(true);
        try t.expectError(failure, handle(ctx, "/reload"));
        try t.expectEqual(@as(usize, 0), Probe.attempted);
        try t.expect(snapshot.commands.ptr == last.commands and cfg.system_prompt.ptr == last.system and cfg.context_prompt.ptr == last.context and themes.arena == last.arena);
        try t.expect(std.meta.eql(presentation, last.presentation) and std.meta.eql(bindings, last.bindings));
        try Fixture.body(a, &snapshot, "/restore-pick-prompt", "Fresh restored prompt.");
        try t.expectEqualStrings("\x1b[38;5;77m", themes.registry.get().accent);
    }

    // The denied files are explicit positives with restorations and final
    // exact exclusions. No enabled package category can now contribute.
    const exhausted: Selector = .{
        .skills = &.{ "+" ++ skill_drop, "-" ++ skill_drop, skill_drop },
        .prompts = &.{ prompt_drop, "+" ++ prompt_drop, "-" ++ prompt_drop },
        .themes = &.{ "-" ++ palette_drop, palette_drop, "+" ++ palette_drop },
    };
    const wildcard_exhausted: Selector = .{
        .skills = &.{ skill_drop, skill_soft, "!skills/restore-*.md", "+" ++ skill_drop, "-" ++ skill_drop },
        .prompts = &.{ prompt_drop, prompt_soft, "!prompts/restore-*.md", "+" ++ prompt_drop, "-" ++ prompt_drop },
        .themes = &.{ "-" ++ palette_drop, palette_drop, palette_soft, "!palettes/restore-*.json", "+" ++ palette_drop },
    };
    for ([_]Selector{ exhausted, wildcard_exhausted }) |requested| {
        try Fixture.policy(a, tmp.dir, requested);
        Probe.reset(true);
        try t.expectEqual(.handled, try handle(ctx, "/reload"));
        try t.expectEqual(@as(usize, 0), Probe.attempted);
        try Fixture.absent(&snapshot, "/skill:restore-pick-skill");
        try Fixture.absent(&snapshot, "/restore-pick-prompt");
        try Fixture.absent(&snapshot, "/skill:restore-keep-skill");
        try Fixture.absent(&snapshot, "/restore-keep-prompt");
        try Fixture.absentDenied(&snapshot, &themes);
        try t.expectError(error.UnknownTheme, themes.registry.select("restore-pick-color"));
        try t.expectEqualStrings("restore-pick-color", themes.cli_selection.?);
        try t.expectEqualStrings("system", themes.registry.get().name);
        try t.expect(std.mem.indexOf(u8, cfg.system_prompt, "Fictional next system.") != null);
        try t.expectEqual(@as(usize, 11), presentation.autocomplete_max_visible);
        try t.expect(bindings.copiesMessage(.f6) and !bindings.copiesMessage(.@"ctrl+x"));
    }

    // Restore each valid policy after all failures and exhaustion.
    for ([_]Selector{ wildcard_reversed, reversed }) |requested| {
        try Fixture.policy(a, tmp.dir, requested);
        Probe.reset(false);
        try t.expectEqual(.handled, try handle(ctx, "/reload"));
        try Fixture.body(a, &snapshot, "/restore-pick-prompt", "Fresh restored prompt.");
        try Fixture.body(a, &snapshot, "/skill:restore-pick-skill", "Fresh restored skill.");
        try t.expectEqualStrings("\x1b[38;5;77m", themes.registry.get().accent);
        try t.expectEqual(@as(usize, 0), Probe.denied);
    }
    try t.expectEqualStrings(registry, try tmp.dir.readFileAlloc(plain, registry_path, a, .limited(4096)));
}
test "held project skill marker parent subtraction denies only its listed leaf across reload" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    const resources = @import("resources.zig");
    const packages = @import("packages.zig");
    tui_render.setSilent(true);
    defer tui_render.setSilent(false);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const bundle = "m04-listed-marker-parent";
    const root = "work/.pi/" ++ bundle;
    const review = "skills/review/SKILL.md";
    const extra = "skills/review-extra/SKILL.md";
    const nested = "skills/review/examples/SKILL.md";
    const ordinary = "skills/review/ordinary.md";
    const policy_path = "work/.pi/settings.json";
    const Selector = struct { source: []const u8, skills: []const []const u8 };
    const Fixture = struct {
        fn write(dir: Io.Dir, path: []const u8, data: []const u8) !void {
            try dir.writeFile(t.io, .{ .sub_path = path, .data = data });
        }

        fn policy(alloc: std.mem.Allocator, dir: Io.Dir, members: []const []const u8) !void {
            const raw = try std.json.Stringify.valueAlloc(alloc, .{ .packages = [_]Selector{.{ .source = "./" ++ bundle, .skills = members }} }, .{});
            try write(dir, policy_path, raw);
        }

        fn hasBody(alloc: std.mem.Allocator, snap: *const resources.Snapshot, command: []const u8, expected: []const u8) !void {
            const expanded = (try snap.expand(alloc, command, "offline", "fixture")) orelse return error.TestUnexpectedResult;
            try t.expect(std.mem.indexOf(u8, expanded, expected) != null);
        }

        fn absent(snap: *const resources.Snapshot, command: []const u8) !void {
            try t.expectError(error.UnknownSkill, snap.expand(t.allocator, command, "offline", "fixture"));
            for (snap.commands) |item| try t.expect(!std.mem.eql(u8, item.name, command[1..]));
        }

        fn survivors(alloc: std.mem.Allocator, snap: *const resources.Snapshot) !void {
            try absent(snap, "/skill:listed-review");
            try hasBody(alloc, snap, "/skill:listed-extra", "Fictional sibling skill.");
            try hasBody(alloc, snap, "/skill:listed-nested", "Fictional nested skill.");
            try hasBody(alloc, snap, "/skill:listed-ordinary", "Fictional ordinary Markdown.");
        }
    };
    const Probe = struct {
        threadlocal var review_dir: ?Io.Dir = null;
        threadlocal var review_marker: usize = 0;
        threadlocal var unlisted_probes: usize = 0;
        threadlocal var total: usize = 0;
        threadlocal var block_all = false;
        threadlocal var block_marker = false;

        fn reset(all: bool, marker: bool) void {
            review_dir = null;
            review_marker = 0;
            unlisted_probes = 0;
            total = 0;
            block_all = all;
            block_marker = marker;
        }

        fn packageProbe(path: []const u8) bool {
            const leaf = std.fs.path.basename(path);
            if (std.mem.eql(u8, leaf, "unlisted-marker")) {
                unlisted_probes += 1;
                return true;
            }
            if (std.mem.eql(u8, leaf, bundle) or std.mem.eql(u8, leaf, "package.json") or
                std.mem.eql(u8, leaf, "SKILL.md") or std.mem.eql(u8, leaf, "ordinary.md"))
            {
                total += 1;
                return block_all;
            }
            return false;
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (packageProbe(path)) return error.AccessDenied;
            const opened = try t.io.vtable.dirOpenDir(userdata, dir, path, flags);
            // A closed directory handle may be reused by another directory.
            if (review_dir) |prior| if (prior.handle == opened.handle) {
                review_dir = null;
            };
            if (std.mem.eql(u8, std.fs.path.basename(path), "review")) review_dir = opened;
            return opened;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (packageProbe(path)) return error.AccessDenied;
            if (std.mem.eql(u8, path, "SKILL.md")) {
                if (review_dir) |held| if (held.handle == dir.handle) {
                    review_marker += 1;
                    if (block_marker) return error.AccessDenied;
                };
            }
            // The held member reader must stat the actual leaf before open;
            // leave its real platform-specific file backend unchanged.
            return t.io.vtable.dirStatFile(userdata, dir, path, flags);
        }
    };
    try tmp.dir.createDirPath(plain, root ++ "/skills/review/examples");
    try tmp.dir.createDirPath(plain, root ++ "/skills/review-extra");
    try tmp.dir.createDirPath(plain, root ++ "/skills/unlisted-marker");
    try Fixture.write(tmp.dir, root ++ "/skills/unlisted-marker/SKILL.md", "---\nname: never-listed\n---\nNever read.");
    try tmp.dir.createDirPath(plain, "profile");
    const positives = [_][]const u8{ review, extra, nested, ordinary };
    const manifest = try std.json.Stringify.valueAlloc(a, .{ .name = "listed-marker-parent", .pi = .{ .skills = positives } }, .{});
    try Fixture.write(tmp.dir, root ++ "/package.json", manifest);
    try Fixture.write(tmp.dir, root ++ "/" ++ review, "---\nname: listed-review\n---\nFictional original marker.");
    try Fixture.write(tmp.dir, root ++ "/" ++ extra, "---\nname: listed-extra\n---\nFictional sibling skill.");
    try Fixture.write(tmp.dir, root ++ "/" ++ nested, "---\nname: listed-nested\n---\nFictional nested skill.");
    try Fixture.write(tmp.dir, root ++ "/" ++ ordinary, "---\nname: listed-ordinary\n---\nFictional ordinary Markdown.");
    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const row: packages.Package = .{ .name = "listed-marker-parent", .path = try tmp.dir.realPathFileAlloc(plain, root, a) };
    const registry = try std.json.Stringify.valueAlloc(a, [_]packages.Package{row}, .{ .emit_null_optional_fields = false });
    try Fixture.write(tmp.dir, "work/.pi/packages.json", registry);
    try Fixture.policy(a, tmp.dir, &positives);
    try Fixture.write(tmp.dir, "work/.pi/SYSTEM.md", "First fictional parent system.");
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenDir = Probe.openDir;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    Probe.reset(false, false);
    defer Probe.reset(false, false);
    const opts: resources.Options = .{
        .trusted = true,
        .no_context_files = true,
        .no_prompt_templates = true,
        .project_package_member_filters = true,
        .no_default_append_system_prompt = true,
    };
    var snapshot = try resources.Snapshot.load(gpa, io, cwd, profile, opts);
    defer snapshot.deinit();
    try Fixture.hasBody(a, &snapshot, "/skill:listed-review", "Fictional original marker.");
    try t.expect(Probe.review_marker > 0 and Probe.total > 0);
    const retained = [_][]const u8{ review, extra, nested, ordinary, "-skills/review" };
    const reversed = [_][]const u8{ "-./skills/review", review, extra, nested, ordinary };
    try Fixture.write(tmp.dir, root ++ "/" ++ review, "\xff");
    try Fixture.policy(a, tmp.dir, &retained);
    Probe.reset(false, true);
    {
        var startup = try resources.Snapshot.load(gpa, io, cwd, profile, opts);
        defer startup.deinit();
        try Fixture.survivors(a, &startup);
        try t.expect(Probe.total > 0);
        try t.expectEqual(@as(usize, 0), Probe.review_marker);
    }
    var sess = try session_mod.Session.init(gpa, "listed-marker-parent-reload", cwd);
    defer sess.deinit();
    var model: ?[]const u8 = null;
    var provider: ?[]const u8 = null;
    var model_owned = false;
    var owned_system: ?[]u8 = try snapshot.systemPrompt(gpa, null);
    defer if (owned_system) |value| gpa.free(value);
    var owned_context: ?[]u8 = try gpa.dupe(u8, snapshot.context_prompt);
    defer if (owned_context) |value| gpa.free(value);
    var cfg = @import("../agent/loop.zig").AgentConfig{ .system_prompt = owned_system.?, .context_prompt = owned_context.? };
    var live: LiveState = .{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .agent_dir = profile,
        .trust_project = true,
        .snapshot = &snapshot,
        .agent_cfg = &cfg,
        .owned_system = &owned_system,
        .owned_context = &owned_context,
        .model_display = &model,
        .model_display_owned = &model_owned,
    };
    const ctx: SlashContext = .{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .sess = &sess,
        .session_dir = null,
        .agent_dir = profile,
        .model = &model,
        .provider = &provider,
        .settings_text = "",
        .live = &live,
    };
    try Fixture.write(tmp.dir, "work/.pi/SYSTEM.md", "Fresh fictional parent system.");
    for ([_][]const []const u8{ &retained, &reversed }) |members| {
        try Fixture.policy(a, tmp.dir, members);
        Probe.reset(false, true);
        try t.expectEqual(.handled, try handle(ctx, "/reload"));
        try Fixture.survivors(a, &snapshot);
        try t.expect(Probe.total > 0);
        try t.expectEqual(@as(usize, 0), Probe.review_marker);
        try t.expect(std.mem.indexOf(u8, cfg.system_prompt, "Fresh fictional parent system.") != null);
    }
    const last = .{ .commands = snapshot.commands.ptr, .system = cfg.system_prompt.ptr, .context = cfg.context_prompt.ptr };
    try Fixture.write(tmp.dir, "work/.pi/SYSTEM.md", "Next fictional parent system.");
    const rejected = [_]struct { members: []const []const u8, failure: anyerror }{
        .{ .members = &.{ review, "-skills/missing" }, .failure = error.InvalidPackageSkillFilter },
        .{ .members = &.{ ordinary, nested, "-skills/review" }, .failure = error.InvalidPackageSkillFilter },
        .{ .members = &.{ review, "-../skills/review" }, .failure = error.InvalidPackageSkillPath },
        .{ .members = &.{ review, "-skills/review", "-" ++ review }, .failure = error.DuplicatePackageSkillPath },
    };
    for (rejected) |example| {
        try Fixture.policy(a, tmp.dir, example.members);
        Probe.reset(true, true);
        try t.expectError(example.failure, handle(ctx, "/reload"));
        try t.expectEqual(@as(usize, 0), Probe.total);
        try t.expect(snapshot.commands.ptr == last.commands and cfg.system_prompt.ptr == last.system and cfg.context_prompt.ptr == last.context);
        try Fixture.survivors(a, &snapshot);
    }
    try Fixture.policy(a, tmp.dir, &.{ "-skills/review", review });
    Probe.reset(true, true);
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try t.expectEqual(@as(usize, 0), Probe.total);
    try Fixture.absent(&snapshot, "/skill:listed-review");
    try Fixture.absent(&snapshot, "/skill:listed-extra");
    try Fixture.absent(&snapshot, "/skill:listed-nested");
    try Fixture.absent(&snapshot, "/skill:listed-ordinary");
    try t.expect(std.mem.indexOf(u8, cfg.system_prompt, "Next fictional parent system.") != null);

    const soft = "!skills/review/SK*.md";
    const restored = [_][]const u8{ review, extra, nested, ordinary, soft, "+skills/review" };
    const restored_reversed = [_][]const u8{ "+./skills/review", soft, review, extra, nested, ordinary };
    try Fixture.write(tmp.dir, root ++ "/" ++ review, "---\nname: listed-review\n---\nRestored explicit marker.");
    try Fixture.policy(a, tmp.dir, &restored);
    Probe.reset(false, false);
    {
        var startup = try resources.Snapshot.load(gpa, io, cwd, profile, opts);
        defer startup.deinit();
        try Fixture.hasBody(a, &startup, "/skill:listed-review", "Restored explicit marker.");
        try Fixture.hasBody(a, &startup, "/skill:listed-nested", "Fictional nested skill.");
        try Fixture.hasBody(a, &startup, "/skill:listed-ordinary", "Fictional ordinary Markdown.");
        try Fixture.absent(&startup, "/skill:never-listed");
        try t.expect(Probe.review_marker > 0 and Probe.unlisted_probes == 0);
    }
    try Fixture.policy(a, tmp.dir, &restored_reversed);
    Probe.reset(false, false);
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try Fixture.hasBody(a, &snapshot, "/skill:listed-review", "Restored explicit marker.");
    try Fixture.hasBody(a, &snapshot, "/skill:listed-extra", "Fictional sibling skill.");
    try t.expect(Probe.review_marker > 0 and Probe.unlisted_probes == 0);
    const restored_state = .{ .commands = snapshot.commands.ptr, .system = cfg.system_prompt.ptr, .context = cfg.context_prompt.ptr };
    try Fixture.write(tmp.dir, "work/.pi/SYSTEM.md", "Later fictional marker system.");
    for ([_]struct { terms: []const []const u8, failure: anyerror }{
        .{ .terms = &.{ review, "+skills/unlisted-marker" }, .failure = error.InvalidPackageSkillPath },
        .{ .terms = &.{ ordinary, nested, "+skills/review" }, .failure = error.InvalidPackageSkillPath },
        .{ .terms = &.{ review, "+skills/review", "+" ++ review }, .failure = error.DuplicatePackageSkillPath },
    }) |bad| {
        try Fixture.policy(a, tmp.dir, bad.terms);
        Probe.reset(true, true);
        try t.expectError(bad.failure, handle(ctx, "/reload"));
        try t.expect(Probe.total == 0 and Probe.unlisted_probes == 0);
        try t.expect(snapshot.commands.ptr == restored_state.commands and cfg.system_prompt.ptr == restored_state.system and cfg.context_prompt.ptr == restored_state.context);
        try Fixture.hasBody(a, &snapshot, "/skill:listed-review", "Restored explicit marker.");
    }
    // A final minus defeats even the restored parent. A corrupt marker
    // is harmless on this reload because its leaf must never be touched.
    try Fixture.write(tmp.dir, root ++ "/" ++ review, "\xff");
    try Fixture.policy(a, tmp.dir, &.{ "-" ++ review, "+skills/review", soft, review, extra, nested, ordinary });
    Probe.reset(false, true);
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try Fixture.survivors(a, &snapshot);
    try Fixture.absent(&snapshot, "/skill:never-listed");
    try t.expect(Probe.total > 0 and Probe.review_marker == 0 and Probe.unlisted_probes == 0);
    try t.expect(std.mem.indexOf(u8, cfg.system_prompt, "Later fictional marker system.") != null);
    try Fixture.write(tmp.dir, root ++ "/" ++ review, "---\nname: listed-review\n---\nRecovered explicit marker.");
    try Fixture.policy(a, tmp.dir, &restored_reversed);
    Probe.reset(false, false);
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try Fixture.hasBody(a, &snapshot, "/skill:listed-review", "Recovered explicit marker.");
    try t.expect(Probe.review_marker > 0 and Probe.unlisted_probes == 0);
}

test "held personal skill marker parent excludes only its exact leaf through startup and reload" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    const resources = @import("resources.zig");
    const packages = @import("packages.zig");
    tui_render.setSilent(true);
    defer tui_render.setSilent(false);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();

    const bundle = "retained-personal-marker-root";
    const root = "profile/" ++ bundle;
    const marker = "skills/review/SKILL.md";
    const sibling = "skills/review-extra/SKILL.md";
    const descendant = "skills/review/examples/SKILL.md";
    const ordinary = "skills/review/ordinary.md";
    const hidden = "skills/hidden/SKILL.md";
    const unknown_root = "unregistered-personal-marker";
    const policy_path = "work/.pi/settings.json";
    const owner_path = "profile/settings.json";
    const owner_registry_path = "profile/packages.json";
    const project_registry_path = "work/.pi/packages.json";
    const Selector = struct { source: []const u8, autoload: bool = false, skills: []const []const u8 };
    const Owner = struct { source: []const u8, skills: []const []const u8 };
    const Fixture = struct {
        fn write(dir: Io.Dir, path: []const u8, data: []const u8) !void {
            try dir.writeFile(t.io, .{ .sub_path = path, .data = data });
        }

        fn policy(alloc: std.mem.Allocator, dir: Io.Dir, source: []const u8, denied: []const []const u8) ![]const u8 {
            const bytes = try std.json.Stringify.valueAlloc(alloc, .{ .packages = [_]Selector{.{ .source = source, .skills = denied }} }, .{});
            try write(dir, policy_path, bytes);
            return bytes;
        }

        fn hasBody(alloc: std.mem.Allocator, snap: *const resources.Snapshot, command: []const u8, expected: []const u8) !void {
            const expanded = (try snap.expand(alloc, command, "offline", "fixture")) orelse return error.TestUnexpectedResult;
            try t.expect(std.mem.indexOf(u8, expanded, expected) != null);
        }

        fn absent(snap: *const resources.Snapshot, command: []const u8) !void {
            try t.expectError(error.UnknownSkill, snap.expand(t.allocator, command, "offline", "fixture"));
            for (snap.commands) |item| try t.expect(!std.mem.eql(u8, item.name, command[1..]));
        }

        fn surviving(alloc: std.mem.Allocator, snap: *const resources.Snapshot, review_present: bool) !void {
            if (review_present)
                try hasBody(alloc, snap, "/skill:retained-review", "Original fictional marker.")
            else
                try absent(snap, "/skill:retained-review");
            try hasBody(alloc, snap, "/skill:retained-sibling", "Fictional sibling marker.");
            try hasBody(alloc, snap, "/skill:retained-descendant", "Fictional descendant marker.");
            try hasBody(alloc, snap, "/skill:retained-ordinary", "Fictional ordinary Markdown.");
            try absent(snap, "/skill:retained-hidden");
            try t.expectEqual(@as(usize, if (review_present) 4 else 3), snap.found.len);
            try t.expectEqual(@as(usize, if (review_present) 4 else 3), snap.commands.len);
            for (snap.commands) |command| {
                try t.expectEqualStrings("user", command.sourceInfo.scope);
                try t.expectEqualStrings("package", command.sourceInfo.origin);
            }
        }
    };

    const Probe = struct {
        threadlocal var canonical_root: []const u8 = "";
        threadlocal var canonical_marker: []const u8 = "";
        threadlocal var canonical_hidden: []const u8 = "";
        threadlocal var canonical_unknown: []const u8 = "";
        threadlocal var marker_stats: usize = 0;
        threadlocal var marker_opens: usize = 0;
        threadlocal var hidden_ops: usize = 0;
        threadlocal var total: usize = 0;
        threadlocal var block_all = false;
        threadlocal var block_marker = false;

        fn reset(all: bool, deny_marker: bool) void {
            marker_stats = 0;
            marker_opens = 0;
            hidden_ops = 0;
            total = 0;
            block_all = all;
            block_marker = deny_marker;
        }

        fn beneath(path: []const u8, base: []const u8) bool {
            return base.len != 0 and std.mem.startsWith(u8, path, base) and
                (path.len == base.len or std.fs.path.isSep(path[base.len]));
        }

        fn observe(path: []const u8) bool {
            const leaf = std.fs.path.basename(path);
            if (beneath(path, canonical_root) or beneath(path, canonical_unknown) or
                std.mem.eql(u8, leaf, "package.json") or std.mem.eql(u8, leaf, "SKILL.md") or std.mem.eql(u8, leaf, "ordinary.md"))
            {
                total += 1;
                return block_all or beneath(path, canonical_unknown);
            }
            return false;
        }

        fn denyHidden(path: []const u8) bool {
            if (std.mem.eql(u8, path, canonical_hidden)) {
                hidden_ops += 1;
                return true;
            }
            return false;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (observe(path) or denyHidden(path)) return error.AccessDenied;
            if (std.mem.eql(u8, path, canonical_marker)) {
                marker_stats += 1;
                if (block_marker) return error.AccessDenied;
            }
            return t.io.vtable.dirStatFile(userdata, dir, path, flags);
        }

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (observe(path) or denyHidden(path)) return error.AccessDenied;
            if (std.mem.eql(u8, path, canonical_marker)) {
                marker_opens += 1;
                if (block_marker) return error.AccessDenied;
            }
            return t.io.vtable.dirOpenFile(userdata, dir, path, flags);
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (observe(path)) return error.AccessDenied;
            return t.io.vtable.dirOpenDir(userdata, dir, path, flags);
        }

        fn noMarker() !void {
            try t.expectEqual(@as(usize, 0), marker_stats + marker_opens + hidden_ops);
        }
    };

    try tmp.dir.createDirPath(plain, root ++ "/skills/review/examples");
    try tmp.dir.createDirPath(plain, root ++ "/skills/review-extra");
    try tmp.dir.createDirPath(plain, root ++ "/skills/hidden");
    try tmp.dir.createDirPath(plain, "work/.pi");
    try tmp.dir.createDirPath(plain, unknown_root);
    const manifest_names = [_][]const u8{ marker, sibling, descendant, ordinary, hidden };
    const manifest = try std.json.Stringify.valueAlloc(a, .{ .name = "retained-marker", .pi = .{ .skills = manifest_names } }, .{});
    try Fixture.write(tmp.dir, root ++ "/package.json", manifest);
    try Fixture.write(tmp.dir, root ++ "/" ++ marker, "---\nname: retained-review\ndescription: fictional review\n---\nOriginal fictional marker.");
    try Fixture.write(tmp.dir, root ++ "/" ++ sibling, "---\nname: retained-sibling\ndescription: fictional sibling\n---\nFictional sibling marker.");
    try Fixture.write(tmp.dir, root ++ "/" ++ descendant, "---\nname: retained-descendant\ndescription: fictional descendant\n---\nFictional descendant marker.");
    try Fixture.write(tmp.dir, root ++ "/" ++ ordinary, "---\nname: retained-ordinary\ndescription: fictional ordinary\n---\nFictional ordinary Markdown.");
    try Fixture.write(tmp.dir, root ++ "/" ++ hidden, "---\nname: retained-hidden\ndescription: not owner selected\n---\nNever selected fictional marker.");
    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const row: packages.Package = .{ .name = "retained-marker", .path = try tmp.dir.realPathFileAlloc(plain, root, a) };
    const source = try std.fmt.allocPrint(a, "path:{s}", .{row.path});
    const unknown = try tmp.dir.realPathFileAlloc(plain, unknown_root, a);
    const positives = [_][]const u8{ marker, sibling, descendant, ordinary };
    const registry = try std.json.Stringify.valueAlloc(a, [_]packages.Package{row}, .{ .emit_null_optional_fields = false });
    const owner = try std.json.Stringify.valueAlloc(a, .{ .packages = [_]Owner{.{ .source = source, .skills = &positives }} }, .{});
    try Fixture.write(tmp.dir, owner_registry_path, registry);
    try Fixture.write(tmp.dir, owner_path, owner);
    try Fixture.write(tmp.dir, project_registry_path, "[]");
    try Fixture.write(tmp.dir, "work/.pi/SYSTEM.md", "First fictional personal parent system.");
    _ = try Fixture.policy(a, tmp.dir, source, &.{});

    Probe.canonical_root = row.path;
    Probe.canonical_marker = try tmp.dir.realPathFileAlloc(plain, root ++ "/" ++ marker, a);
    Probe.canonical_hidden = try tmp.dir.realPathFileAlloc(plain, root ++ "/" ++ hidden, a);
    Probe.canonical_unknown = unknown;
    defer {
        Probe.canonical_root = "";
        Probe.canonical_marker = "";
        Probe.canonical_hidden = "";
        Probe.canonical_unknown = "";
        Probe.reset(false, false);
    }
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.open;
    table.dirOpenDir = Probe.openDir;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    var opts: resources.Options = .{
        .trusted = true,
        .no_context_files = true,
        .no_prompt_templates = true,
        .project_package_member_filters = true,
        .no_default_append_system_prompt = true,
    };
    Probe.reset(false, false);
    var snapshot = try resources.Snapshot.load(gpa, io, cwd, profile, opts);
    defer snapshot.deinit();
    try Fixture.surviving(a, &snapshot, true);
    try t.expect(Probe.marker_stats > 0 and Probe.marker_opens > 0 and Probe.total > 0);
    try t.expectEqual(@as(usize, 0), Probe.hidden_ops);

    // A project parent delta has no effect without trust and the existing
    // member-filter opt-in; a known safely retained marker is still loaded.
    _ = try Fixture.policy(a, tmp.dir, row.path, &.{"-skills/review"});
    for ([_]bool{ false, true }) |trusted| {
        opts.trusted = trusted;
        opts.project_package_member_filters = !trusted;
        Probe.reset(false, false);
        var inert = try resources.Snapshot.load(gpa, io, cwd, profile, opts);
        defer inert.deinit();
        try Fixture.surviving(a, &inert, true);
        try t.expect(Probe.marker_stats > 0 and Probe.marker_opens > 0);
        try t.expectEqual(@as(usize, 0), Probe.hidden_ops);
    }
    opts.project_package_member_filters = true;
    // A hard-denied, invalid marker proves no stat/open can occur while a
    // same-prefix sibling, immediate ordinary file and descendant survive.
    try Fixture.write(tmp.dir, root ++ "/" ++ marker, "\xff");
    for ([_][]const u8{ source, row.path }) |identity| {
        for ([_][]const u8{ "-skills/review", "-./skills/review" }) |parent| {
            _ = try Fixture.policy(a, tmp.dir, identity, &.{parent});
            Probe.reset(false, true);
            var startup = try resources.Snapshot.load(gpa, io, cwd, profile, opts);
            defer startup.deinit();
            try Fixture.surviving(a, &startup, false);
            try Probe.noMarker();
            try t.expect(Probe.total > 0);
        }
    }

    var sess = try session_mod.Session.init(gpa, "retained-personal-marker-parent-reload", cwd);
    defer sess.deinit();
    var model: ?[]const u8 = null;
    var provider: ?[]const u8 = null;
    var model_owned = false;
    var owned_system: ?[]u8 = try snapshot.systemPrompt(gpa, null);
    defer if (owned_system) |value| gpa.free(value);
    var owned_context: ?[]u8 = try gpa.dupe(u8, snapshot.context_prompt);
    defer if (owned_context) |value| gpa.free(value);
    var cfg = @import("../agent/loop.zig").AgentConfig{ .system_prompt = owned_system.?, .context_prompt = owned_context.? };
    var live: LiveState = .{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .agent_dir = profile,
        .trust_project = true,
        .snapshot = &snapshot,
        .agent_cfg = &cfg,
        .owned_system = &owned_system,
        .owned_context = &owned_context,
        .model_display = &model,
        .model_display_owned = &model_owned,
    };
    const ctx: SlashContext = .{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .sess = &sess,
        .session_dir = null,
        .agent_dir = profile,
        .model = &model,
        .provider = &provider,
        .settings_text = "",
        .live = &live,
    };
    try Fixture.write(tmp.dir, "work/.pi/SYSTEM.md", "Fresh fictional personal parent system.");
    for ([_][]const u8{ "-skills/review", "-./skills/review" }) |parent| {
        _ = try Fixture.policy(a, tmp.dir, row.path, &.{parent});
        Probe.reset(false, true);
        try t.expectEqual(.handled, try handle(ctx, "/reload"));
        try Fixture.surviving(a, &snapshot, false);
        try Probe.noMarker();
        try t.expect(Probe.total > 0);
        try t.expect(std.mem.indexOf(u8, cfg.system_prompt, "Fresh fictional personal parent system.") != null);
    }

    const last = .{ .commands = snapshot.commands.ptr, .system = cfg.system_prompt.ptr, .context = cfg.context_prompt.ptr };
    try Fixture.write(tmp.dir, "work/.pi/SYSTEM.md", "Next fictional personal parent system.");
    for ([_]struct { denied: []const []const u8, failure: anyerror }{
        .{ .denied = &.{"-skills/hidden"}, .failure = error.InvalidPackageSkillPath },
        .{ .denied = &.{"-skills/missing"}, .failure = error.InvalidPackageSkillPath },
        .{ .denied = &.{"-skills/REVIEW"}, .failure = error.InvalidPackageSkillPath },
        .{ .denied = &.{"-review"}, .failure = error.InvalidPackageSkillPath },
        .{ .denied = &.{"-skills/review/.."}, .failure = error.InvalidPackageSkillPath },
        .{ .denied = &.{"!skills/review"}, .failure = error.InvalidPackageSkillPath },
        .{ .denied = &.{"+skills/review"}, .failure = error.InvalidPackageSkillFilter },
        .{ .denied = &.{ "-skills/review", "-./skills/review" }, .failure = error.DuplicatePackageSkillPath },
        .{ .denied = &.{ "-skills/review", "-" ++ marker }, .failure = error.DuplicatePackageSkillPath },
        .{ .denied = &.{ "-" ++ marker, "-./skills/review" }, .failure = error.DuplicatePackageSkillPath },
        .{ .denied = &.{ "-skills/review", "!" ++ marker }, .failure = error.DuplicatePackageSkillPath },
        .{ .denied = &.{ "!skills/review/*.md", "-skills/review" }, .failure = error.DuplicatePackageSkillPath },
        .{ .denied = &.{ "-skills/review", "!./skills/review/*.md" }, .failure = error.DuplicatePackageSkillPath },
    }) |attempt| {
        _ = try Fixture.policy(a, tmp.dir, row.path, attempt.denied);
        Probe.reset(true, true);
        try t.expectError(attempt.failure, handle(ctx, "/reload"));
        try t.expectEqual(@as(usize, 0), Probe.total);
        try Probe.noMarker();
        try t.expect(snapshot.commands.ptr == last.commands and cfg.system_prompt.ptr == last.system and cfg.context_prompt.ptr == last.context);
        try Fixture.surviving(a, &snapshot, false);
    }

    _ = try Fixture.policy(a, tmp.dir, unknown, &.{"-skills/review"});
    Probe.reset(true, true);
    try t.expectError(error.UnboundPersonalPackageDelta, handle(ctx, "/reload"));
    try t.expectEqual(@as(usize, 0), Probe.total);
    _ = try Fixture.policy(a, tmp.dir, row.path, &.{"-skills/review"});
    try Fixture.write(tmp.dir, owner_path, "{}");
    Probe.reset(true, true);
    try t.expectError(error.ProjectPackageDeltaRequiresTypedMembers, handle(ctx, "/reload"));
    try t.expectEqual(@as(usize, 0), Probe.total);
    try Fixture.write(tmp.dir, owner_path, "{\"packages\":[]}");
    Probe.reset(true, true);
    try t.expectError(error.UnboundPersonalPackageDelta, handle(ctx, "/reload"));
    try t.expectEqual(@as(usize, 0), Probe.total);
    try Fixture.write(tmp.dir, owner_path, owner);
    var shadow = row;
    shadow.skills_enabled = false;
    shadow.prompts_enabled = false;
    try Fixture.write(tmp.dir, project_registry_path, try std.json.Stringify.valueAlloc(a, [_]packages.Package{shadow}, .{ .emit_null_optional_fields = false }));
    Probe.reset(true, true);
    try t.expectError(error.UnsupportedProjectPackageMemberField, handle(ctx, "/reload"));
    try t.expectEqual(@as(usize, 0), Probe.total);
    try Probe.noMarker();
    try t.expect(snapshot.commands.ptr == last.commands and cfg.system_prompt.ptr == last.system and cfg.context_prompt.ptr == last.context);
    try Fixture.surviving(a, &snapshot, false);

    try Fixture.write(tmp.dir, project_registry_path, "[]");
    const valid = try Fixture.policy(a, tmp.dir, source, &.{"-./skills/review"});
    Probe.reset(false, true);
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try Fixture.surviving(a, &snapshot, false);
    try Probe.noMarker();
    try t.expect(std.mem.indexOf(u8, cfg.system_prompt, "Next fictional personal parent system.") != null);
    try t.expectEqualStrings(valid, try tmp.dir.readFileAlloc(plain, policy_path, a, .limited(16 * 1024)));
    try t.expectEqualStrings(owner, try tmp.dir.readFileAlloc(plain, owner_path, a, .limited(16 * 1024)));
    try t.expectEqualStrings(registry, try tmp.dir.readFileAlloc(plain, owner_registry_path, a, .limited(16 * 1024)));
    try t.expectEqualStrings("[]", try tmp.dir.readFileAlloc(plain, project_registry_path, a, .limited(16 * 1024)));

    // Removing only the project delta restores the unchanged owner baseline.
    try Fixture.write(tmp.dir, root ++ "/" ++ marker, "---\nname: retained-review\ndescription: fictional review\n---\nOriginal fictional marker.");
    _ = try Fixture.policy(a, tmp.dir, row.path, &.{});
    Probe.reset(false, false);
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try Fixture.surviving(a, &snapshot, true);
    try t.expect(Probe.marker_stats > 0 and Probe.marker_opens > 0);
    try t.expectEqual(@as(usize, 0), Probe.hidden_ops);
    try t.expectEqualStrings(owner, try tmp.dir.readFileAlloc(plain, owner_path, a, .limited(16 * 1024)));
    try t.expectEqualStrings(registry, try tmp.dir.readFileAlloc(plain, owner_registry_path, a, .limited(16 * 1024)));
}

test "held personal parent-relative identity narrows CWD registration across startup and reload" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    const resources = @import("resources.zig");
    const packages = @import("packages.zig");
    const builtin = @import("builtin");
    tui_render.setSilent(true);
    defer tui_render.setSilent(false);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();

    const target_root = "work/vendor/retained";
    const counterpart_root = "work/.pi/vendor/retained";
    const unknown_root = "work/vendor/unregistered-identity";
    const keep_skill = "skills/parent-cwd-keep-skill.md";
    const drop_skill = "skills/parent-cwd-drop-skill.md";
    const keep_prompt = "prompts/parent-cwd-keep.md";
    const drop_prompt = "prompts/parent-cwd-drop.md";
    const keep_palette = "palettes/parent-cwd-keep.json";
    const drop_palette = "palettes/parent-cwd-drop.json";
    const peer_skill = "skills/parent-pi-skill.md";
    const peer_prompt = "prompts/parent-pi-prompt.md";
    const peer_palette = "palettes/parent-pi-color.json";
    const policy_path = "work/.pi/settings.json";
    const owner_path = "profile/settings.json";
    const project_registry_path = "work/.pi/packages.json";
    const owner_registry_path = "profile/packages.json";
    const portable = "../vendor/retained";
    const native = "..\\vendor\\retained";

    const Delta = struct {
        source: []const u8,
        autoload: bool = false,
        skills: []const []const u8 = &.{"-" ++ drop_skill},
        prompts: []const []const u8 = &.{"-" ++ drop_prompt},
        themes: []const []const u8 = &.{"-" ++ drop_palette},
    };
    const Owner = struct { source: []const u8, skills: []const []const u8, prompts: []const []const u8, themes: []const []const u8 };
    const Fixture = struct {
        fn write(dir: Io.Dir, path: []const u8, bytes: []const u8) !void {
            try dir.writeFile(t.io, .{ .sub_path = path, .data = bytes });
        }

        fn policy(alloc: std.mem.Allocator, dir: Io.Dir, entries: []const Delta) ![]const u8 {
            const raw = try std.json.Stringify.valueAlloc(alloc, .{ .packages = entries }, .{});
            try write(dir, policy_path, raw);
            return raw;
        }

        fn content(alloc: std.mem.Allocator, snap: *const resources.Snapshot, command: []const u8, expected: []const u8) !void {
            const body = (try snap.expand(alloc, command, "offline", "fixture")) orelse return error.TestUnexpectedResult;
            try t.expect(std.mem.indexOf(u8, body, expected) != null);
        }

        fn hasColor(palettes: *const theme.Snapshot, name: []const u8) bool {
            for (palettes.registry.items.items) |palette| {
                if (std.mem.eql(u8, palette.name, name)) return true;
            }
            return false;
        }

        fn check(alloc: std.mem.Allocator, snap: *const resources.Snapshot, palettes: *const theme.Snapshot, narrowed: bool) !void {
            try content(alloc, snap, "/parent-cwd-keep", "Retained CWD fictional prompt.");
            try content(alloc, snap, "/skill:parent-cwd-keep-skill", "Retained CWD fictional skill.");
            try content(alloc, snap, "/parent-pi-prompt", "Independent settings-root fictional prompt.");
            try content(alloc, snap, "/skill:parent-pi-skill", "Independent settings-root fictional skill.");
            try t.expect(hasColor(palettes, "parent-cwd-keep-color"));
            try t.expect(hasColor(palettes, "parent-pi-color"));
            if (narrowed) {
                try t.expect((try snap.expand(alloc, "/parent-cwd-drop", "offline", "fixture")) == null);
                try t.expectError(error.UnknownSkill, snap.expand(alloc, "/skill:parent-cwd-drop-skill", "offline", "fixture"));
                try t.expect(!hasColor(palettes, "parent-cwd-drop-color"));
            } else {
                try content(alloc, snap, "/parent-cwd-drop", "Otherwise retained CWD fictional prompt.");
                try content(alloc, snap, "/skill:parent-cwd-drop-skill", "Otherwise retained CWD fictional skill.");
                try t.expect(hasColor(palettes, "parent-cwd-drop-color"));
            }
            try t.expectEqual(@as(usize, if (narrowed) 2 else 3), snap.found.len);
            try t.expectEqual(@as(usize, if (narrowed) 4 else 6), snap.commands.len);
            for (snap.commands) |command| {
                try t.expectEqualStrings("user", command.sourceInfo.scope);
                try t.expectEqualStrings("package", command.sourceInfo.origin);
            }
        }
    };
    const Probe = struct {
        threadlocal var target: []const u8 = "";
        threadlocal var counterpart: []const u8 = "";
        threadlocal var unknown: []const u8 = "";
        threadlocal var block_all = false;
        threadlocal var block_drop = false;
        threadlocal var total: usize = 0;
        threadlocal var dropped: usize = 0;
        threadlocal var target_ops: usize = 0;
        threadlocal var counterpart_ops: usize = 0;

        fn reset(all: bool, deny_drop: bool) void {
            block_all = all;
            block_drop = deny_drop;
            total = 0;
            dropped = 0;
            target_ops = 0;
            counterpart_ops = 0;
        }

        fn beneath(path: []const u8, root: []const u8) bool {
            return root.len != 0 and std.mem.startsWith(u8, path, root) and
                (path.len == root.len or std.fs.path.isSep(path[root.len]));
        }

        fn blocked(path: []const u8) bool {
            const leaf = std.fs.path.basename(path);
            const is_target = beneath(path, target) or std.mem.startsWith(u8, leaf, "parent-cwd-");
            const is_counterpart = beneath(path, counterpart) or std.mem.startsWith(u8, leaf, "parent-pi-");
            const is_unknown = beneath(path, unknown) or std.mem.eql(u8, leaf, "unregistered-identity");
            if (is_target) target_ops += 1;
            if (is_counterpart) counterpart_ops += 1;
            if (is_target or is_counterpart or is_unknown or std.mem.eql(u8, leaf, "retained") or std.mem.eql(u8, leaf, "package.json"))
                total += 1;
            if (is_unknown or (block_all and (is_target or is_counterpart or std.mem.eql(u8, leaf, "retained") or std.mem.eql(u8, leaf, "package.json")))) return true;
            if (std.mem.eql(u8, leaf, std.fs.path.basename(drop_skill)) or std.mem.eql(u8, leaf, std.fs.path.basename(drop_prompt)) or std.mem.eql(u8, leaf, std.fs.path.basename(drop_palette))) {
                dropped += 1;
                return block_drop;
            }
            return false;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (blocked(path)) return error.AccessDenied;
            return t.io.vtable.dirStatFile(userdata, dir, path, flags);
        }

        fn openFile(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (blocked(path)) return error.AccessDenied;
            var file = try t.io.vtable.dirOpenFile(userdata, dir, path, flags);
            // The decorated native open pointer otherwise hides the pinned
            // Windows Threaded package snapshot handle mode. Adjust only
            // the exact synthetic package/known palette no-follow reads.
            if (comptime builtin.os.tag == .windows and std.mem.eql(u8, builtin.zig_version_string, "0.16.0")) {
                const native_vtable = Io.Threaded.global_single_threaded.io().vtable;
                const leaf = std.fs.path.basename(path);
                if ((std.mem.eql(u8, leaf, "package.json") or std.mem.eql(u8, leaf, std.fs.path.basename(keep_palette)) or
                    std.mem.eql(u8, leaf, std.fs.path.basename(drop_palette)) or std.mem.eql(u8, leaf, std.fs.path.basename(peer_palette))) and
                    flags.mode == .read_only and !flags.allow_directory and !flags.follow_symlinks and flags.resolve_beneath and
                    t.io.vtable.dirOpenFile == native_vtable.dirOpenFile and t.io.vtable.fileReadPositional == native_vtable.fileReadPositional)
                    file.flags.nonblocking = true;
            }
            return file;
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, flags: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (blocked(path)) return error.AccessDenied;
            return t.io.vtable.dirOpenDir(userdata, dir, path, flags);
        }
    };

    for ([_][]const u8{ target_root, counterpart_root }) |root| {
        try tmp.dir.createDirPath(plain, try std.fmt.allocPrint(a, "{s}/skills", .{root}));
        try tmp.dir.createDirPath(plain, try std.fmt.allocPrint(a, "{s}/prompts", .{root}));
        try tmp.dir.createDirPath(plain, try std.fmt.allocPrint(a, "{s}/palettes", .{root}));
    }
    try tmp.dir.createDirPath(plain, "profile");
    try tmp.dir.createDirPath(plain, unknown_root);
    const target_manifest = try std.json.Stringify.valueAlloc(a, .{ .name = "parent-cwd", .pi = .{
        .skills = [_][]const u8{ keep_skill, drop_skill },
        .prompts = [_][]const u8{ keep_prompt, drop_prompt },
        .themes = [_][]const u8{ keep_palette, drop_palette },
    } }, .{});
    const counterpart_manifest = try std.json.Stringify.valueAlloc(a, .{ .name = "parent-pi", .pi = .{
        .skills = [_][]const u8{peer_skill},
        .prompts = [_][]const u8{peer_prompt},
        .themes = [_][]const u8{peer_palette},
    } }, .{});
    try Fixture.write(tmp.dir, target_root ++ "/package.json", target_manifest);
    try Fixture.write(tmp.dir, counterpart_root ++ "/package.json", counterpart_manifest);
    try Fixture.write(tmp.dir, target_root ++ "/" ++ keep_skill, "---\nname: parent-cwd-keep-skill\ndescription: retained skill\n---\nRetained CWD fictional skill.");
    try Fixture.write(tmp.dir, target_root ++ "/" ++ drop_skill, "---\nname: parent-cwd-drop-skill\ndescription: otherwise retained skill\n---\nOtherwise retained CWD fictional skill.");
    try Fixture.write(tmp.dir, target_root ++ "/" ++ keep_prompt, "Retained CWD fictional prompt.");
    try Fixture.write(tmp.dir, target_root ++ "/" ++ drop_prompt, "Otherwise retained CWD fictional prompt.");
    try Fixture.write(tmp.dir, target_root ++ "/" ++ keep_palette, "{\"name\":\"parent-cwd-keep-color\",\"colors\":{\"accent\":28}}");
    try Fixture.write(tmp.dir, target_root ++ "/" ++ drop_palette, "{\"name\":\"parent-cwd-drop-color\",\"colors\":{\"accent\":38}}");
    try Fixture.write(tmp.dir, counterpart_root ++ "/" ++ peer_skill, "---\nname: parent-pi-skill\ndescription: independent skill\n---\nIndependent settings-root fictional skill.");
    try Fixture.write(tmp.dir, counterpart_root ++ "/" ++ peer_prompt, "Independent settings-root fictional prompt.");
    try Fixture.write(tmp.dir, counterpart_root ++ "/" ++ peer_palette, "{\"name\":\"parent-pi-color\",\"colors\":{\"accent\":48}}");

    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const target: packages.Package = .{ .name = "parent-cwd", .path = try tmp.dir.realPathFileAlloc(plain, target_root, a) };
    const counterpart: packages.Package = .{ .name = "parent-pi", .path = try tmp.dir.realPathFileAlloc(plain, counterpart_root, a) };
    const target_key = try std.fmt.allocPrint(a, "path:{s}", .{target.path});
    const counterpart_key = try std.fmt.allocPrint(a, "path:{s}", .{counterpart.path});
    const owner_rows = [_]Owner{
        .{ .source = target_key, .skills = &.{ keep_skill, drop_skill }, .prompts = &.{ keep_prompt, drop_prompt }, .themes = &.{ keep_palette, drop_palette } },
        .{ .source = counterpart_key, .skills = &.{peer_skill}, .prompts = &.{peer_prompt}, .themes = &.{peer_palette} },
    };
    const owner = try std.json.Stringify.valueAlloc(a, .{ .packages = owner_rows }, .{});
    const owner_peer = try std.json.Stringify.valueAlloc(a, .{ .packages = [_]Owner{owner_rows[1]} }, .{});
    const registry = try std.json.Stringify.valueAlloc(a, [_]packages.Package{ target, counterpart }, .{ .emit_null_optional_fields = false });
    const peer_registry = try std.json.Stringify.valueAlloc(a, [_]packages.Package{counterpart}, .{ .emit_null_optional_fields = false });
    try Fixture.write(tmp.dir, owner_path, owner);
    try Fixture.write(tmp.dir, owner_registry_path, registry);
    try Fixture.write(tmp.dir, project_registry_path, "[]");
    try Fixture.write(tmp.dir, "work/.pi/SYSTEM.md", "First fictional relative identity system.");
    _ = try Fixture.policy(a, tmp.dir, &.{.{ .source = portable }});

    Probe.target = target.path;
    Probe.counterpart = counterpart.path;
    Probe.unknown = try tmp.dir.realPathFileAlloc(plain, unknown_root, a);
    defer {
        Probe.target = "";
        Probe.counterpart = "";
        Probe.unknown = "";
        Probe.reset(false, false);
    }
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.openFile;
    table.dirOpenDir = Probe.openDir;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    const resources_opts: resources.Options = .{
        .trusted = true,
        .no_context_files = true,
        .project_package_member_filters = true,
        .project_package_palette_filters = true,
        .no_default_append_system_prompt = true,
    };
    const theme_opts: theme.Snapshot.Options = .{
        .agent_dir = profile,
        .project_dir = cwd,
        .paths = &.{},
        .disabled = false,
        .package_themes = true,
        .project_package_palette_filters = true,
    };

    for ([_]bool{ false, true }) |trusted| {
        var inactive_resources = resources_opts;
        inactive_resources.trusted = trusted;
        inactive_resources.project_package_member_filters = !trusted;
        var inactive_theme = theme_opts;
        inactive_theme.project_dir = if (trusted) cwd else null;
        inactive_theme.project_package_palette_filters = !trusted;
        Probe.reset(false, false);
        var inactive = try resources.Snapshot.load(gpa, io, cwd, profile, inactive_resources);
        defer inactive.deinit();
        var colors = try theme.Snapshot.init(gpa, io, inactive_theme);
        defer colors.deinit();
        try Fixture.check(a, &inactive, &colors, false);
        try t.expect(Probe.dropped > 0 and Probe.target_ops > 0 and Probe.counterpart_ops > 0);
    }
    const aliases: []const []const u8 = if (builtin.os.tag == .windows) &.{ portable, native, target_key, target.path } else &.{ portable, target_key, target.path };
    for (aliases) |identity| {
        _ = try Fixture.policy(a, tmp.dir, &.{.{ .source = identity }});
        Probe.reset(false, true);
        var startup = try resources.Snapshot.load(gpa, io, cwd, profile, resources_opts);
        defer startup.deinit();
        var colors = try theme.Snapshot.init(gpa, io, theme_opts);
        defer colors.deinit();
        try Fixture.check(a, &startup, &colors, true);
        try t.expectEqual(@as(usize, 0), Probe.dropped);
        try t.expect(Probe.target_ops > 0 and Probe.counterpart_ops > 0);
    }
    if (builtin.os.tag != .windows) {
        _ = try Fixture.policy(a, tmp.dir, &.{.{ .source = native }});
        Probe.reset(true, true);
        try t.expectError(error.UnsupportedProjectPackageMemberSource, resources.Snapshot.load(gpa, io, cwd, profile, resources_opts));
        try t.expectError(error.UnsupportedProjectPackageMemberSource, theme.Snapshot.init(gpa, io, theme_opts));
        try t.expectEqual(@as(usize, 0), Probe.total);
    }
    // Both actual startup projections reject duplicate equivalence and an
    // existing but unregistered CWD target before probing any package.
    for ([_]struct { entries: []const Delta, failure: anyerror }{
        .{ .entries = &.{ .{ .source = portable }, .{ .source = target_key } }, .failure = error.DuplicateProjectPackageMemberSource },
        .{ .entries = &.{.{ .source = "../vendor/unregistered-identity" }}, .failure = error.UnboundPersonalPackageDelta },
    }) |attempt| {
        _ = try Fixture.policy(a, tmp.dir, attempt.entries);
        Probe.reset(true, true);
        try t.expectError(attempt.failure, resources.Snapshot.load(gpa, io, cwd, profile, resources_opts));
        try t.expectError(attempt.failure, theme.Snapshot.init(gpa, io, theme_opts));
        try t.expectEqual(@as(usize, 0), Probe.total);
    }

    _ = try Fixture.policy(a, tmp.dir, &.{.{ .source = portable }});
    Probe.reset(false, true);
    var snapshot = try resources.Snapshot.load(gpa, io, cwd, profile, resources_opts);
    defer snapshot.deinit();
    var themes = try theme.Snapshot.init(gpa, io, theme_opts);
    defer themes.deinit();
    defer tui_render.setPalette(.{});
    try themes.selectExplicitCli("parent-cwd-keep-color");
    try Fixture.check(a, &snapshot, &themes, true);
    var sess = try session_mod.Session.init(gpa, "personal-parent-relative-reload", cwd);
    defer sess.deinit();
    var model: ?[]const u8 = null;
    var provider: ?[]const u8 = null;
    var model_owned = false;
    var owned_system: ?[]u8 = try snapshot.systemPrompt(gpa, null);
    defer if (owned_system) |value| gpa.free(value);
    var owned_context: ?[]u8 = try gpa.dupe(u8, snapshot.context_prompt);
    defer if (owned_context) |value| gpa.free(value);
    var cfg = @import("../agent/loop.zig").AgentConfig{ .system_prompt = owned_system.?, .context_prompt = owned_context.? };
    var live: LiveState = .{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .agent_dir = profile,
        .trust_project = true,
        .snapshot = &snapshot,
        .agent_cfg = &cfg,
        .owned_system = &owned_system,
        .owned_context = &owned_context,
        .model_display = &model,
        .model_display_owned = &model_owned,
    };
    const ctx: SlashContext = .{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .sess = &sess,
        .session_dir = null,
        .agent_dir = profile,
        .model = &model,
        .provider = &provider,
        .settings_text = "",
        .live = &live,
        .themes = &themes,
    };
    try Fixture.write(tmp.dir, "work/.pi/SYSTEM.md", "Fresh fictional relative identity system.");
    for (aliases) |identity| {
        _ = try Fixture.policy(a, tmp.dir, &.{.{ .source = identity }});
        Probe.reset(false, true);
        try t.expectEqual(.handled, try handle(ctx, "/reload"));
        try Fixture.check(a, &snapshot, &themes, true);
        try t.expectEqual(@as(usize, 0), Probe.dropped);
        try t.expect(Probe.target_ops > 0 and Probe.counterpart_ops > 0);
        try t.expectEqualStrings("parent-cwd-keep-color", themes.registry.get().name);
        try t.expect(std.mem.indexOf(u8, cfg.system_prompt, "Fresh fictional relative identity system.") != null);
    }
    const last = .{ .commands = snapshot.commands.ptr, .system = cfg.system_prompt.ptr, .context = cfg.context_prompt.ptr, .theme_arena = themes.arena };
    try Fixture.write(tmp.dir, "work/.pi/SYSTEM.md", "Next fictional relative identity system.");
    for (aliases) |identity| {
        for ([_]bool{ false, true }) |reverse| {
            const first = if (reverse) identity else portable;
            const second = if (reverse) portable else identity;
            _ = try Fixture.policy(a, tmp.dir, &.{ .{ .source = first }, .{ .source = second } });
            Probe.reset(true, true);
            try t.expectError(error.DuplicateProjectPackageMemberSource, handle(ctx, "/reload"));
            try t.expectEqual(@as(usize, 0), Probe.total);
            try t.expect(snapshot.commands.ptr == last.commands and cfg.system_prompt.ptr == last.system and cfg.context_prompt.ptr == last.context and themes.arena == last.theme_arena);
            try Fixture.check(a, &snapshot, &themes, true);
        }
    }
    for ([_]struct { identity: []const u8, failure: anyerror }{
        .{ .identity = "../vendor/unregistered-identity", .failure = error.UnboundPersonalPackageDelta },
        .{ .identity = "../Vendor/retained", .failure = error.UnboundPersonalPackageDelta },
        .{ .identity = "./vendor/retained", .failure = error.UnsupportedProjectPackageMemberSource },
        .{ .identity = "vendor/retained", .failure = error.UnsupportedProjectPackageMemberSource },
        .{ .identity = "../../vendor/retained", .failure = error.UnsupportedProjectPackageMemberSource },
        .{ .identity = "../vendor\\retained", .failure = error.UnsupportedProjectPackageMemberSource },
        .{ .identity = "..\\vendor/retained", .failure = error.UnsupportedProjectPackageMemberSource },
        .{ .identity = "../vendor/../retained", .failure = error.UnsupportedProjectPackageMemberSource },
    }) |attempt| {
        _ = try Fixture.policy(a, tmp.dir, &.{.{ .source = attempt.identity }});
        Probe.reset(true, true);
        try t.expectError(attempt.failure, handle(ctx, "/reload"));
        try t.expectEqual(@as(usize, 0), Probe.total);
        try t.expect(snapshot.commands.ptr == last.commands and cfg.system_prompt.ptr == last.system and cfg.context_prompt.ptr == last.context and themes.arena == last.theme_arena);
        try Fixture.check(a, &snapshot, &themes, true);
    }

    // The distinct .pi counterpart must not become a fallback if the exact
    // CWD row is withheld by owner selection or removed from the registry.
    _ = try Fixture.policy(a, tmp.dir, &.{.{ .source = portable }});
    try Fixture.write(tmp.dir, owner_path, owner_peer);
    Probe.reset(true, true);
    try t.expectError(error.UnboundPersonalPackageDelta, handle(ctx, "/reload"));
    try t.expectEqual(@as(usize, 0), Probe.total);
    try Fixture.write(tmp.dir, owner_path, owner);
    try Fixture.write(tmp.dir, owner_registry_path, peer_registry);
    Probe.reset(true, true);
    try t.expectError(error.UnboundPersonalPackageDelta, handle(ctx, "/reload"));
    try t.expectEqual(@as(usize, 0), Probe.total);
    try Fixture.write(tmp.dir, owner_registry_path, registry);

    var disabled = target;
    disabled.skills_enabled = false;
    disabled.prompts_enabled = false;
    try Fixture.write(tmp.dir, project_registry_path, try std.json.Stringify.valueAlloc(a, [_]packages.Package{disabled}, .{ .emit_null_optional_fields = false }));
    Probe.reset(true, true);
    try t.expectError(error.UnsupportedProjectPackageMemberField, handle(ctx, "/reload"));
    try t.expectEqual(@as(usize, 0), Probe.total);
    try t.expect(snapshot.commands.ptr == last.commands and cfg.system_prompt.ptr == last.system and cfg.context_prompt.ptr == last.context and themes.arena == last.theme_arena);
    try Fixture.check(a, &snapshot, &themes, true);
    try t.expectEqualStrings("parent-cwd-keep-color", themes.registry.get().name);
    try Fixture.write(tmp.dir, project_registry_path, "[]");

    const valid = try Fixture.policy(a, tmp.dir, &.{.{ .source = portable }});
    Probe.reset(false, true);
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try Fixture.check(a, &snapshot, &themes, true);
    try t.expectEqual(@as(usize, 0), Probe.dropped);
    try t.expect(Probe.target_ops > 0 and Probe.counterpart_ops > 0);
    try t.expectEqualStrings("parent-cwd-keep-color", themes.registry.get().name);
    try t.expect(std.mem.indexOf(u8, cfg.system_prompt, "Next fictional relative identity system.") != null);
    try t.expectEqualStrings(valid, try tmp.dir.readFileAlloc(plain, policy_path, a, .limited(16 * 1024)));
    try t.expectEqualStrings(owner, try tmp.dir.readFileAlloc(plain, owner_path, a, .limited(16 * 1024)));
    try t.expectEqualStrings(registry, try tmp.dir.readFileAlloc(plain, owner_registry_path, a, .limited(16 * 1024)));
    try t.expectEqualStrings("[]", try tmp.dir.readFileAlloc(plain, project_registry_path, a, .limited(16 * 1024)));
}

test "held owner sibling identity preserves explicit membership across startup and reload" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    const resources = @import("resources.zig");
    const packages = @import("packages.zig");
    const builtin = @import("builtin");
    tui_render.setSilent(true);
    defer tui_render.setSilent(false);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();

    const profile_root = "owner-tree/agent";
    const sibling_root = "owner-tree/packages/local-global-pkg";
    const withheld_root = "owner-tree/packages/withheld-sibling";
    const unknown_root = "owner-tree/packages/unregistered-sibling";
    const inside_root = profile_root ++ "/inside";
    const owner_path = profile_root ++ "/settings.json";
    const owner_registry = profile_root ++ "/packages.json";
    const project_registry = "work/.pi/packages.json";
    const project_settings = "work/.pi/settings.json";
    const portable = "../packages/local-global-pkg";
    const native = "..\\packages\\local-global-pkg";
    const keep_skill = "skills/owner-sibling-keep-skill.md";
    const drop_skill = "skills/owner-sibling-drop-skill.md";
    const keep_prompt = "prompts/owner-sibling-keep.md";
    const drop_prompt = "prompts/owner-sibling-drop.md";
    const keep_palette = "palettes/owner-sibling-keep.json";
    const drop_palette = "palettes/owner-sibling-drop.json";
    const conventional_palette = "themes/owner-sibling-conventional.json";
    const unlisted_palette = "palettes/owner-sibling-unlisted.json";

    const Owner = struct {
        source: []const u8,
        skills: ?[]const []const u8 = &.{keep_skill},
        prompts: ?[]const []const u8 = &.{keep_prompt},
        themes: ?[]const []const u8 = &.{keep_palette},
    };
    const Fixture = struct {
        fn write(dir: Io.Dir, path: []const u8, bytes: []const u8) !void {
            try dir.writeFile(t.io, .{ .sub_path = path, .data = bytes });
        }

        fn policy(alloc: std.mem.Allocator, dir: Io.Dir, entries: []const Owner) ![]const u8 {
            const raw = try std.json.Stringify.valueAlloc(alloc, .{ .packages = entries }, .{ .emit_null_optional_fields = false });
            try write(dir, owner_path, raw);
            return raw;
        }

        fn hasColor(palettes: *const theme.Snapshot, name: []const u8) bool {
            for (palettes.registry.items.items) |palette| if (std.mem.eql(u8, palette.name, name)) return true;
            return false;
        }

        fn checkMarkdown(alloc: std.mem.Allocator, snap: *const resources.Snapshot) !void {
            try t.expectEqualStrings("Explicit fictional sibling prompt.", (try snap.expand(alloc, "/owner-sibling-keep", "offline", "fixture")).?);
            const skill = (try snap.expand(alloc, "/skill:owner-sibling-keep-skill", "offline", "fixture")) orelse return error.TestUnexpectedResult;
            try t.expect(std.mem.indexOf(u8, skill, "Explicit fictional sibling skill.") != null);
            try t.expect((try snap.expand(alloc, "/owner-sibling-drop", "offline", "fixture")) == null);
            try t.expectError(error.UnknownSkill, snap.expand(alloc, "/skill:owner-sibling-drop-skill", "offline", "fixture"));
            try t.expectEqual(@as(usize, 1), snap.found.len);
            try t.expectEqual(@as(usize, 2), snap.commands.len);
            for (snap.commands) |command| {
                try t.expectEqualStrings("user", command.sourceInfo.scope);
                try t.expectEqualStrings("package", command.sourceInfo.origin);
            }
        }

        fn check(alloc: std.mem.Allocator, snap: *const resources.Snapshot, palettes: *const theme.Snapshot) !void {
            try checkMarkdown(alloc, snap);
            try t.expect(hasColor(palettes, "owner-sibling-keep-color"));
            try t.expect(!hasColor(palettes, "owner-sibling-drop-color"));
            try t.expect(!hasColor(palettes, "owner-sibling-conventional-color"));
            try t.expect(!hasColor(palettes, "owner-sibling-unlisted-color"));
        }

        fn omittedThemes(alloc: std.mem.Allocator, snap: *const resources.Snapshot, palettes: *const theme.Snapshot, markdown_empty: bool) !void {
            if (markdown_empty) {
                try t.expectEqual(@as(usize, 0), snap.found.len);
                try t.expectEqual(@as(usize, 0), snap.commands.len);
            } else try checkMarkdown(alloc, snap);
            try t.expect(hasColor(palettes, "owner-sibling-keep-color"));
            try t.expect(hasColor(palettes, "owner-sibling-drop-color"));
            try t.expect(!hasColor(palettes, "owner-sibling-conventional-color"));
            try t.expect(!hasColor(palettes, "owner-sibling-unlisted-color"));
        }

        fn empty(snap: *const resources.Snapshot, palettes: *const theme.Snapshot) !void {
            try t.expectEqual(@as(usize, 0), snap.found.len);
            try t.expectEqual(@as(usize, 0), snap.commands.len);
            try t.expect(!hasColor(palettes, "owner-sibling-keep-color"));
            try t.expect(!hasColor(palettes, "owner-sibling-drop-color"));
            try t.expect(!hasColor(palettes, "owner-sibling-conventional-color"));
            try t.expect(!hasColor(palettes, "owner-sibling-unlisted-color"));
        }
    };
    const Probe = struct {
        threadlocal var target: []const u8 = "";
        threadlocal var withheld: []const u8 = "";
        threadlocal var unknown: []const u8 = "";
        threadlocal var inside: []const u8 = "";
        threadlocal var case_sibling: []const u8 = "";
        threadlocal var admit_case = false;
        threadlocal var block_all = false;
        threadlocal var total: usize = 0;
        threadlocal var denied: usize = 0;
        threadlocal var selected_ops: usize = 0;
        threadlocal var palette_ops: usize = 0;
        threadlocal var extra_palette_ops: usize = 0;
        threadlocal var conventional_ops: usize = 0;
        threadlocal var allow_declared_palette = false;
        threadlocal var target_handle: ?Io.Dir = null;

        fn reset(all: bool) void {
            block_all = all;
            total = 0;
            denied = 0;
            selected_ops = 0;
            palette_ops = 0;
            extra_palette_ops = 0;
            conventional_ops = 0;
            allow_declared_palette = false;
            target_handle = null;
        }

        fn under(path: []const u8, root: []const u8) bool {
            return root.len != 0 and std.mem.startsWith(u8, path, root) and
                (path.len == root.len or std.fs.path.isSep(path[root.len]));
        }

        fn blocked(path: []const u8) bool {
            const leaf = std.fs.path.basename(path);
            const is_case_path = under(path, case_sibling) or std.mem.eql(u8, leaf, "owner-case-prompt.md");
            const is_case_sibling = admit_case and is_case_path;
            const outside = (is_case_path and !admit_case) or under(path, withheld) or under(path, unknown) or under(path, inside) or
                std.mem.eql(u8, leaf, "withheld-sibling") or std.mem.eql(u8, leaf, "unregistered-sibling") or (std.mem.eql(u8, leaf, "inside") and !is_case_sibling) or
                std.mem.eql(u8, leaf, "withheld.md") or std.mem.eql(u8, leaf, "inside.md");
            const extra_palette = std.mem.eql(u8, leaf, std.fs.path.basename(drop_palette));
            if (extra_palette or std.mem.eql(u8, leaf, std.fs.path.basename(keep_palette))) palette_ops += 1;
            if (extra_palette) extra_palette_ops += 1;
            const owner_unselected = std.mem.eql(u8, leaf, std.fs.path.basename(drop_skill)) or std.mem.eql(u8, leaf, std.fs.path.basename(drop_prompt)) or std.mem.eql(u8, leaf, std.fs.path.basename(unlisted_palette)) or (extra_palette and !allow_declared_palette);
            const selected = under(path, target) or is_case_sibling or std.mem.startsWith(u8, leaf, "owner-sibling-") or std.mem.eql(u8, leaf, "local-global-pkg");
            if (selected) selected_ops += 1;
            const observed = outside or owner_unselected or selected or std.mem.eql(u8, leaf, "package.json");
            if (observed) total += 1;
            if (outside or owner_unselected) {
                denied += 1;
                return true;
            }
            return observed and block_all;
        }

        fn conventional(dir: Io.Dir, path: []const u8) bool {
            const leaf = std.fs.path.basename(path);
            var denied_conventional = std.mem.eql(u8, leaf, std.fs.path.basename(conventional_palette)) or
                (under(path, target) and std.mem.eql(u8, leaf, "themes"));
            if (std.mem.eql(u8, path, "themes")) {
                if (target_handle) |held| {
                    if (held.handle == dir.handle) denied_conventional = true;
                }
            }
            if (denied_conventional) {
                conventional_ops += 1;
                total += 1;
                denied += 1;
            }
            return denied_conventional;
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (conventional(dir, path) or blocked(path)) return error.AccessDenied;
            return t.io.vtable.dirStatFile(userdata, dir, path, opts);
        }

        fn openFile(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (conventional(dir, path) or blocked(path)) return error.AccessDenied;
            var file = try t.io.vtable.dirOpenFile(userdata, dir, path, opts);
            // Test-only exact native pinned Windows snapshot wrapper.
            if (comptime builtin.os.tag == .windows and std.mem.eql(u8, builtin.zig_version_string, "0.16.0")) {
                const native_vtable = Io.Threaded.global_single_threaded.io().vtable;
                const leaf = std.fs.path.basename(path);
                if ((std.mem.eql(u8, leaf, "package.json") or std.mem.eql(u8, leaf, std.fs.path.basename(keep_palette)) or std.mem.eql(u8, leaf, std.fs.path.basename(drop_palette))) and
                    opts.mode == .read_only and !opts.allow_directory and !opts.follow_symlinks and opts.resolve_beneath and
                    t.io.vtable.dirOpenFile == native_vtable.dirOpenFile and t.io.vtable.fileReadPositional == native_vtable.fileReadPositional)
                    file.flags.nonblocking = true;
            }
            return file;
        }

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (conventional(dir, path) or blocked(path)) return error.AccessDenied;
            const opened = try t.io.vtable.dirOpenDir(userdata, dir, path, opts);
            // Track the selected fixture root's held handle, including
            // reuse after close, so a relative conventional themes stat or
            // directory-open cannot escape the synthetic denial witness.
            if (target_handle) |prior| {
                if (prior.handle == opened.handle) target_handle = null;
            }
            if (std.mem.eql(u8, std.fs.path.basename(path), "local-global-pkg")) target_handle = opened;
            return opened;
        }
    };

    try tmp.dir.createDirPath(plain, sibling_root ++ "/skills");
    try tmp.dir.createDirPath(plain, sibling_root ++ "/prompts");
    try tmp.dir.createDirPath(plain, sibling_root ++ "/palettes");
    try tmp.dir.createDirPath(plain, sibling_root ++ "/themes");
    try tmp.dir.createDirPath(plain, withheld_root ++ "/prompts");
    try tmp.dir.createDirPath(plain, inside_root ++ "/prompts");
    try tmp.dir.createDirPath(plain, unknown_root);
    try tmp.dir.createDirPath(plain, "work/.pi");
    const manifest = try std.json.Stringify.valueAlloc(a, .{ .name = "owner-sibling", .pi = .{
        .skills = [_][]const u8{ keep_skill, drop_skill },
        .prompts = [_][]const u8{ keep_prompt, drop_prompt },
        .themes = [_][]const u8{ keep_palette, drop_palette },
    } }, .{});
    try Fixture.write(tmp.dir, sibling_root ++ "/package.json", manifest);
    try Fixture.write(tmp.dir, sibling_root ++ "/" ++ keep_skill, "---\nname: owner-sibling-keep-skill\ndescription: explicit fictional skill\n---\nExplicit fictional sibling skill.");
    try Fixture.write(tmp.dir, sibling_root ++ "/" ++ drop_skill, "---\nname: owner-sibling-drop-skill\ndescription: never selected\n---\nUnselected fictional skill.");
    try Fixture.write(tmp.dir, sibling_root ++ "/" ++ keep_prompt, "Explicit fictional sibling prompt.");
    try Fixture.write(tmp.dir, sibling_root ++ "/" ++ drop_prompt, "Unselected fictional prompt.");
    try Fixture.write(tmp.dir, sibling_root ++ "/" ++ keep_palette, "{\"name\":\"owner-sibling-keep-color\",\"colors\":{\"accent\":31}}");
    try Fixture.write(tmp.dir, sibling_root ++ "/" ++ drop_palette, "{\"name\":\"owner-sibling-drop-color\",\"colors\":{\"accent\":41}}");
    try Fixture.write(tmp.dir, sibling_root ++ "/" ++ conventional_palette, "{\"name\":\"owner-sibling-conventional-color\",\"colors\":{\"accent\":51}}");
    try Fixture.write(tmp.dir, sibling_root ++ "/" ++ unlisted_palette, "{\"name\":\"owner-sibling-unlisted-color\",\"colors\":{\"accent\":61}}");
    try Fixture.write(tmp.dir, withheld_root ++ "/package.json", "{\"name\":\"withheld-sibling\",\"pi\":{\"prompts\":[\"prompts/withheld.md\"]}}");
    try Fixture.write(tmp.dir, withheld_root ++ "/prompts/withheld.md", "Never selected sibling registration.");
    try Fixture.write(tmp.dir, inside_root ++ "/package.json", "{\"name\":\"inside-profile\",\"pi\":{\"prompts\":[\"prompts/inside.md\"]}}");
    try Fixture.write(tmp.dir, inside_root ++ "/prompts/inside.md", "Never selected redundant profile reentry.");

    const profile = try tmp.dir.realPathFileAlloc(plain, profile_root, a);
    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const target: packages.Package = .{ .name = "owner-sibling", .path = try tmp.dir.realPathFileAlloc(plain, sibling_root, a) };
    const withheld: packages.Package = .{ .name = "withheld-sibling", .path = try tmp.dir.realPathFileAlloc(plain, withheld_root, a) };
    const inside: packages.Package = .{ .name = "inside-profile", .path = try tmp.dir.realPathFileAlloc(plain, inside_root, a) };
    const exact = try std.fmt.allocPrint(a, "path:{s}", .{target.path});
    const registry = try std.json.Stringify.valueAlloc(a, [_]packages.Package{ target, withheld, inside }, .{ .emit_null_optional_fields = false });
    try Fixture.write(tmp.dir, owner_registry, registry);
    try Fixture.write(tmp.dir, project_registry, "[]");
    try Fixture.write(tmp.dir, project_settings, "{}");
    try Fixture.write(tmp.dir, "work/.pi/SYSTEM.md", "First fictional owner sibling system.");
    _ = try Fixture.policy(a, tmp.dir, &.{.{ .source = portable }});

    Probe.target = target.path;
    Probe.withheld = withheld.path;
    Probe.inside = inside.path;
    Probe.unknown = try tmp.dir.realPathFileAlloc(plain, unknown_root, a);
    defer {
        Probe.target = "";
        Probe.withheld = "";
        Probe.inside = "";
        Probe.case_sibling = "";
        Probe.admit_case = false;
        Probe.unknown = "";
        Probe.reset(false);
    }
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.openFile;
    table.dirOpenDir = Probe.openDir;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    const resource_opts: resources.Options = .{
        .trusted = true,
        .no_context_files = true,
        .project_package_member_filters = true,
        .project_package_palette_filters = true,
        .no_default_append_system_prompt = true,
    };
    const theme_opts: theme.Snapshot.Options = .{
        .agent_dir = profile,
        .project_dir = cwd,
        .paths = &.{},
        .disabled = false,
        .package_themes = true,
        .project_package_palette_filters = true,
    };
    const aliases: []const []const u8 = if (builtin.os.tag == .windows) &.{ portable, native, exact } else &.{ portable, exact };
    for (aliases) |identity| {
        _ = try Fixture.policy(a, tmp.dir, &.{.{ .source = identity }});
        Probe.reset(false);
        var startup = try resources.Snapshot.load(gpa, io, cwd, profile, resource_opts);
        defer startup.deinit();
        var colors = try theme.Snapshot.init(gpa, io, theme_opts);
        defer colors.deinit();
        try Fixture.check(a, &startup, &colors);
        try t.expectEqual(@as(usize, 0), Probe.denied);
        try t.expect(Probe.selected_ops > 0);
    }
    if (builtin.os.tag != .windows) {
        _ = try Fixture.policy(a, tmp.dir, &.{.{ .source = native }});
        Probe.reset(true);
        try t.expectError(error.UnsupportedPackageSelectionSource, resources.Snapshot.load(gpa, io, cwd, profile, resource_opts));
        try t.expectError(error.UnsupportedPackageSelectionSource, theme.Snapshot.init(gpa, io, theme_opts));
        try t.expectEqual(@as(usize, 0), Probe.total);
    }
    // Windows refuses either spelling of this potential case-folded
    // profile reentry before touching the existing lower-case inside row.
    const refused_reentry: []const []const u8 = if (builtin.os.tag == .windows) &.{ "../AGENT/inside", "..\\AGENT\\inside" } else &.{"..\\AGENT\\inside"};
    for (refused_reentry) |identity| {
        _ = try Fixture.policy(a, tmp.dir, &.{.{ .source = identity }});
        Probe.reset(true);
        try t.expectError(error.UnsupportedPackageSelectionSource, resources.Snapshot.load(gpa, io, cwd, profile, resource_opts));
        try t.expectError(error.UnsupportedPackageSelectionSource, theme.Snapshot.init(gpa, io, theme_opts));
        try t.expectEqual(@as(usize, 0), Probe.total + Probe.denied);
    }
    // Unlike a project delta, this existing owner profile selection keeps
    // its authority with the project untrusted; no project route is needed.
    _ = try Fixture.policy(a, tmp.dir, &.{.{ .source = portable }});
    var no_trust = resource_opts;
    no_trust.trusted = false;
    var no_project = theme_opts;
    no_project.project_dir = null;
    Probe.reset(false);
    {
        var startup = try resources.Snapshot.load(gpa, io, cwd, profile, no_trust);
        defer startup.deinit();
        var colors = try theme.Snapshot.init(gpa, io, no_project);
        defer colors.deinit();
        try Fixture.check(a, &startup, &colors);
        try t.expectEqual(@as(usize, 0), Probe.denied);
    }

    for ([_]Owner{
        .{ .source = portable, .skills = &.{}, .prompts = &.{}, .themes = &.{} },
        .{ .source = "../packages/unregistered-sibling" },
    }) |entry| {
        _ = try Fixture.policy(a, tmp.dir, &.{entry});
        Probe.reset(true);
        var empty_resources = try resources.Snapshot.load(gpa, io, cwd, profile, resource_opts);
        defer empty_resources.deinit();
        var empty_colors = try theme.Snapshot.init(gpa, io, theme_opts);
        defer empty_colors.deinit();
        try Fixture.empty(&empty_resources, &empty_colors);
        try t.expectEqual(@as(usize, 0), Probe.total + Probe.denied);
    }

    for ([_]struct { entries: []const Owner, failure: anyerror }{
        .{ .entries = &.{ .{ .source = portable }, .{ .source = exact } }, .failure = error.DuplicateFilteredPackageSelection },
        .{ .entries = &.{.{ .source = portable, .skills = null, .themes = null }}, .failure = error.UnsupportedPackageSelectionSource },
        .{ .entries = &.{.{ .source = portable, .prompts = null, .themes = null }}, .failure = error.UnsupportedPackageSelectionSource },
        .{ .entries = &.{.{ .source = "../agent/inside" }}, .failure = error.UnsupportedPackageSelectionSource },
    }) |attempt| {
        _ = try Fixture.policy(a, tmp.dir, attempt.entries);
        Probe.reset(true);
        try t.expectError(attempt.failure, resources.Snapshot.load(gpa, io, cwd, profile, resource_opts));
        try t.expectError(attempt.failure, theme.Snapshot.init(gpa, io, theme_opts));
        try t.expectEqual(@as(usize, 0), Probe.total);
    }

    _ = try Fixture.policy(a, tmp.dir, &.{.{ .source = portable }});
    Probe.reset(false);
    var snapshot = try resources.Snapshot.load(gpa, io, cwd, profile, resource_opts);
    defer snapshot.deinit();
    var themes = try theme.Snapshot.init(gpa, io, theme_opts);
    defer themes.deinit();
    defer tui_render.setPalette(.{});
    try themes.selectExplicitCli("owner-sibling-keep-color");
    var sess = try session_mod.Session.init(gpa, "held-owner-sibling-reload", cwd);
    defer sess.deinit();
    var model: ?[]const u8 = null;
    var provider: ?[]const u8 = null;
    var model_owned = false;
    var owned_system: ?[]u8 = try snapshot.systemPrompt(gpa, null);
    defer if (owned_system) |bytes| gpa.free(bytes);
    var owned_context: ?[]u8 = try gpa.dupe(u8, snapshot.context_prompt);
    defer if (owned_context) |bytes| gpa.free(bytes);
    var cfg = @import("../agent/loop.zig").AgentConfig{ .system_prompt = owned_system.?, .context_prompt = owned_context.? };
    var live: LiveState = .{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .agent_dir = profile,
        .trust_project = true,
        .snapshot = &snapshot,
        .agent_cfg = &cfg,
        .owned_system = &owned_system,
        .owned_context = &owned_context,
        .model_display = &model,
        .model_display_owned = &model_owned,
    };
    const ctx: SlashContext = .{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .sess = &sess,
        .session_dir = null,
        .agent_dir = profile,
        .model = &model,
        .provider = &provider,
        .settings_text = "",
        .live = &live,
        .themes = &themes,
    };
    try Fixture.write(tmp.dir, "work/.pi/SYSTEM.md", "Fresh fictional owner sibling system.");
    for (aliases) |identity| {
        _ = try Fixture.policy(a, tmp.dir, &.{.{ .source = identity }});
        Probe.reset(false);
        try t.expectEqual(.handled, try handle(ctx, "/reload"));
        try Fixture.check(a, &snapshot, &themes);
        try t.expectEqual(@as(usize, 0), Probe.denied);
        try t.expect(Probe.selected_ops > 0);
        try t.expectEqualStrings("owner-sibling-keep-color", themes.registry.get().name);
        try t.expect(std.mem.indexOf(u8, cfg.system_prompt, "Fresh fictional owner sibling system.") != null);
    }

    const last = .{ .commands = snapshot.commands.ptr, .system = cfg.system_prompt.ptr, .context = cfg.context_prompt.ptr, .theme_arena = themes.arena };
    try Fixture.write(tmp.dir, "work/.pi/SYSTEM.md", "Next fictional owner sibling system.");
    for (aliases) |identity| {
        for ([_]bool{ false, true }) |reverse| {
            const first = if (reverse) identity else portable;
            const second = if (reverse) portable else identity;
            _ = try Fixture.policy(a, tmp.dir, &.{ .{ .source = first }, .{ .source = second } });
            Probe.reset(true);
            try t.expectError(error.DuplicateFilteredPackageSelection, handle(ctx, "/reload"));
            try t.expectEqual(@as(usize, 0), Probe.total + Probe.denied);
            try t.expect(snapshot.commands.ptr == last.commands and cfg.system_prompt.ptr == last.system and cfg.context_prompt.ptr == last.context and themes.arena == last.theme_arena);
            try Fixture.check(a, &snapshot, &themes);
        }
    }
    for ([_]Owner{
        .{ .source = portable, .skills = null },
        .{ .source = portable, .prompts = null },
        .{ .source = portable, .skills = null, .themes = null },
        .{ .source = portable, .prompts = null, .themes = null },
        .{ .source = "../agent/inside" },
        .{ .source = "../../packages/local-global-pkg" },
        .{ .source = "../packages\\local-global-pkg" },
        .{ .source = "..\\packages/local-global-pkg" },
        .{ .source = "packages//local-global-pkg" },
        .{ .source = target.path },
    }) |entry| {
        _ = try Fixture.policy(a, tmp.dir, &.{entry});
        Probe.reset(true);
        try t.expectError(error.UnsupportedPackageSelectionSource, handle(ctx, "/reload"));
        try t.expectEqual(@as(usize, 0), Probe.total + Probe.denied);
        try t.expect(snapshot.commands.ptr == last.commands and cfg.system_prompt.ptr == last.system and cfg.context_prompt.ptr == last.context and themes.arena == last.theme_arena);
        try Fixture.check(a, &snapshot, &themes);
    }
    for (refused_reentry) |identity| {
        _ = try Fixture.policy(a, tmp.dir, &.{.{ .source = identity }});
        Probe.reset(true);
        try t.expectError(error.UnsupportedPackageSelectionSource, handle(ctx, "/reload"));
        try t.expectEqual(@as(usize, 0), Probe.total + Probe.denied);
        try t.expect(snapshot.commands.ptr == last.commands and cfg.system_prompt.ptr == last.system and cfg.context_prompt.ptr == last.context and themes.arena == last.theme_arena);
        try Fixture.check(a, &snapshot, &themes);
    }
    try Fixture.write(tmp.dir, owner_path, "{\"packages\":[\"../packages/local-global-pkg\"]}");
    Probe.reset(true);
    try t.expectError(error.UnsupportedPackageSelectionSource, handle(ctx, "/reload"));
    try t.expectEqual(@as(usize, 0), Probe.total + Probe.denied);
    try t.expect(snapshot.commands.ptr == last.commands and cfg.system_prompt.ptr == last.system and cfg.context_prompt.ptr == last.context and themes.arena == last.theme_arena);
    try Fixture.check(a, &snapshot, &themes);

    // A valid but unknown exact sibling and an explicitly empty retained
    // sibling both yield no loaded resources, not implicit default-all.
    for ([_]Owner{
        .{ .source = "../packages/unregistered-sibling" },
        .{ .source = portable, .skills = &.{}, .prompts = &.{}, .themes = &.{} },
    }) |entry| {
        _ = try Fixture.policy(a, tmp.dir, &.{entry});
        Probe.reset(true);
        try t.expectEqual(.handled, try handle(ctx, "/reload"));
        try Fixture.empty(&snapshot, &themes);
        try t.expectEqual(@as(usize, 0), Probe.total + Probe.denied);
    }

    // On Linux the differently cased directory is genuinely distinct.
    // Register only the synthetic uppercase sibling for this extra phase;
    // its exact prompt is admitted without opening lower-case profile data.
    if (builtin.os.tag == .linux) {
        const case_root = "owner-tree/AGENT/inside";
        try tmp.dir.createDirPath(plain, case_root ++ "/prompts");
        const case_path = try tmp.dir.realPathFileAlloc(plain, case_root, a);
        try t.expect(!std.mem.eql(u8, case_path, inside.path));
        try Fixture.write(tmp.dir, case_root ++ "/package.json", "{\"name\":\"exact-case-sibling\",\"pi\":{\"prompts\":[\"prompts/owner-case-prompt.md\"]}}");
        try Fixture.write(tmp.dir, case_root ++ "/prompts/owner-case-prompt.md", "Distinct case-sensitive fictional sibling prompt.");
        const case_row: packages.Package = .{ .name = "exact-case-sibling", .path = case_path };
        Probe.case_sibling = case_row.path;
        Probe.admit_case = true;
        try Fixture.write(tmp.dir, owner_registry, try std.json.Stringify.valueAlloc(a, [_]packages.Package{case_row}, .{ .emit_null_optional_fields = false }));
        _ = try Fixture.policy(a, tmp.dir, &.{.{ .source = "../AGENT/inside", .skills = &.{}, .prompts = &.{"prompts/owner-case-prompt.md"}, .themes = &.{} }});
        Probe.reset(false);
        {
            var case_startup = try resources.Snapshot.load(gpa, io, cwd, profile, resource_opts);
            defer case_startup.deinit();
            var case_colors = try theme.Snapshot.init(gpa, io, theme_opts);
            defer case_colors.deinit();
            try t.expectEqualStrings("Distinct case-sensitive fictional sibling prompt.", (try case_startup.expand(a, "/owner-case-prompt", "offline", "fixture")).?);
            try t.expectEqual(@as(usize, 1), case_startup.commands.len);
            try t.expect(!Fixture.hasColor(&case_colors, "owner-sibling-keep-color"));
            try t.expect(Probe.selected_ops > 0);
            try t.expectEqual(@as(usize, 0), Probe.denied);
        }
        Probe.reset(false);
        try t.expectEqual(.handled, try handle(ctx, "/reload"));
        try t.expectEqualStrings("Distinct case-sensitive fictional sibling prompt.", (try snapshot.expand(a, "/owner-case-prompt", "offline", "fixture")).?);
        try t.expectEqual(@as(usize, 1), snapshot.commands.len);
        try t.expect(!Fixture.hasColor(&themes, "owner-sibling-keep-color"));
        try t.expect(Probe.selected_ops > 0);
        try t.expectEqual(@as(usize, 0), Probe.denied);
        try Fixture.write(tmp.dir, owner_registry, registry);
        Probe.admit_case = false;
    }

    const final_owner = try Fixture.policy(a, tmp.dir, &.{.{ .source = portable }});
    var shadow = target;
    shadow.skills_enabled = false;
    shadow.prompts_enabled = false;
    try Fixture.write(tmp.dir, project_registry, try std.json.Stringify.valueAlloc(a, [_]packages.Package{shadow}, .{ .emit_null_optional_fields = false }));
    Probe.reset(true);
    {
        var disabled = try resources.Snapshot.load(gpa, io, cwd, profile, resource_opts);
        defer disabled.deinit();
        var colors = try theme.Snapshot.init(gpa, io, theme_opts);
        defer colors.deinit();
        try Fixture.empty(&disabled, &colors);
        try t.expectEqual(@as(usize, 0), Probe.total + Probe.denied);
    }
    Probe.reset(true);
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try Fixture.empty(&snapshot, &themes);
    try t.expectEqual(@as(usize, 0), Probe.total + Probe.denied);
    // An untrusted project cannot shadow the retained owner registration.
    Probe.reset(false);
    {
        var untrusted = try resources.Snapshot.load(gpa, io, cwd, profile, no_trust);
        defer untrusted.deinit();
        var colors = try theme.Snapshot.init(gpa, io, no_project);
        defer colors.deinit();
        try Fixture.check(a, &untrusted, &colors);
        try t.expectEqual(@as(usize, 0), Probe.denied);
    }

    try Fixture.write(tmp.dir, project_registry, "[]");
    Probe.reset(false);
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try Fixture.check(a, &snapshot, &themes);
    try t.expectEqual(@as(usize, 0), Probe.denied);
    try t.expect(Probe.selected_ops > 0);
    try t.expectEqualStrings("owner-sibling-keep-color", themes.registry.get().name);
    try t.expect(std.mem.indexOf(u8, cfg.system_prompt, "Next fictional owner sibling system.") != null);
    try t.expectEqualStrings(final_owner, try tmp.dir.readFileAlloc(plain, owner_path, a, .limited(16 * 1024)));
    try t.expectEqualStrings(registry, try tmp.dir.readFileAlloc(plain, owner_registry, a, .limited(16 * 1024)));
    try t.expectEqualStrings("[]", try tmp.dir.readFileAlloc(plain, project_registry, a, .limited(16 * 1024)));
    try t.expectEqualStrings("{}", try tmp.dir.readFileAlloc(plain, project_settings, a, .limited(16 * 1024)));

    // Omitted themes alone may use the existing literal manifest palette
    // list. Explicit Markdown selections stay narrow (or wholly empty),
    // and the physically existing conventional palette stays hard-denied.
    for (aliases) |identity| {
        for ([_]bool{ false, true }) |markdown_empty| {
            const skill_list: []const []const u8 = if (markdown_empty) &.{} else &.{keep_skill};
            const prompt_list: []const []const u8 = if (markdown_empty) &.{} else &.{keep_prompt};
            _ = try Fixture.policy(a, tmp.dir, &.{.{ .source = identity, .skills = skill_list, .prompts = prompt_list, .themes = null }});
            Probe.reset(false);
            Probe.allow_declared_palette = true;
            var startup = try resources.Snapshot.load(gpa, io, cwd, profile, resource_opts);
            defer startup.deinit();
            if (markdown_empty) try t.expectEqual(@as(usize, 0), Probe.total + Probe.denied);
            try t.expectEqual(@as(usize, 0), Probe.palette_ops);
            var colors = try theme.Snapshot.init(gpa, io, theme_opts);
            defer colors.deinit();
            try Fixture.omittedThemes(a, &startup, &colors, markdown_empty);
            try t.expect(Probe.extra_palette_ops > 0 and Probe.palette_ops > 0);
            try t.expectEqual(@as(usize, 0), Probe.denied + Probe.conventional_ops);
        }
    }
    const omitted_live = try Fixture.policy(a, tmp.dir, &.{.{ .source = portable, .themes = null }});
    Probe.reset(false);
    Probe.allow_declared_palette = true;
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try Fixture.omittedThemes(a, &snapshot, &themes, false);
    try t.expectEqual(@as(usize, 0), Probe.denied + Probe.conventional_ops);
    try t.expect(Probe.extra_palette_ops > 0);
    try t.expectEqualStrings("owner-sibling-keep-color", themes.registry.get().name);

    const last_omitted = .{ .commands = snapshot.commands.ptr, .system = cfg.system_prompt.ptr, .context = cfg.context_prompt.ptr, .theme_arena = themes.arena };
    // JSON null is not omission, and a missing Markdown list or equivalent
    // duplicate still refuses before touching either package projection.
    for ([_]struct { raw: []const u8, failure: anyerror }{
        .{ .raw = "{\"packages\":[{\"source\":\"../packages/local-global-pkg\",\"skills\":[],\"prompts\":[],\"themes\":null}]}", .failure = error.InvalidPackagePaletteFilter },
        .{ .raw = "{\"packages\":[{\"source\":\"../packages/local-global-pkg\",\"prompts\":[]}]}", .failure = error.UnsupportedPackageSelectionSource },
        .{ .raw = "{\"packages\":[{\"source\":\"../packages/local-global-pkg\",\"skills\":[]}]}", .failure = error.UnsupportedPackageSelectionSource },
        .{ .raw = "{\"packages\":[\"../packages/local-global-pkg\"]}", .failure = error.UnsupportedPackageSelectionSource },
        .{ .raw = try std.json.Stringify.valueAlloc(a, .{ .packages = [_]Owner{ .{ .source = portable, .themes = null }, .{ .source = exact } } }, .{ .emit_null_optional_fields = false }), .failure = error.DuplicateFilteredPackageSelection },
    }) |attempt| {
        try Fixture.write(tmp.dir, owner_path, attempt.raw);
        Probe.reset(true);
        try t.expectError(attempt.failure, handle(ctx, "/reload"));
        try t.expectEqual(@as(usize, 0), Probe.total + Probe.denied + Probe.conventional_ops);
        try t.expect(snapshot.commands.ptr == last_omitted.commands and cfg.system_prompt.ptr == last_omitted.system and cfg.context_prompt.ptr == last_omitted.context and themes.arena == last_omitted.theme_arena);
        try Fixture.omittedThemes(a, &snapshot, &themes, false);
        try t.expectEqualStrings("owner-sibling-keep-color", themes.registry.get().name);
    }

    // Use explicit empty Markdown lists while probing only the omitted
    // palette route. A malformed or renamed manifest must abort atomically
    // before any palette leaf or conventional directory is touched.
    const omitted_empty_markdown = try Fixture.policy(a, tmp.dir, &.{.{ .source = portable, .skills = &.{}, .prompts = &.{}, .themes = null }});
    for ([_]struct { bytes: []const u8, failure: anyerror }{
        .{ .bytes = "{\"name\":\"owner-sibling\",\"pi\":{\"themes\":[\"palettes/*.json\"]}}", .failure = error.InvalidPackagePalettePath },
        .{ .bytes = "{\"name\":\"changed-sibling\",\"pi\":{\"themes\":[\"palettes/owner-sibling-keep.json\"]}}", .failure = error.PackagePaletteIdentityChanged },
    }) |attempt| {
        try Fixture.write(tmp.dir, sibling_root ++ "/package.json", attempt.bytes);
        Probe.reset(false);
        Probe.allow_declared_palette = true;
        try t.expectError(attempt.failure, theme.Snapshot.init(gpa, io, theme_opts));
        try t.expect(Probe.selected_ops > 0);
        try t.expectEqual(@as(usize, 0), Probe.palette_ops + Probe.denied + Probe.conventional_ops);
        Probe.reset(false);
        Probe.allow_declared_palette = true;
        try t.expectError(attempt.failure, handle(ctx, "/reload"));
        try t.expect(Probe.selected_ops > 0);
        try t.expectEqual(@as(usize, 0), Probe.palette_ops + Probe.denied + Probe.conventional_ops);
        try t.expect(snapshot.commands.ptr == last_omitted.commands and cfg.system_prompt.ptr == last_omitted.system and cfg.context_prompt.ptr == last_omitted.context and themes.arena == last_omitted.theme_arena);
        try Fixture.omittedThemes(a, &snapshot, &themes, false);
        try t.expectEqualStrings("owner-sibling-keep-color", themes.registry.get().name);
    }

    // No explicit palette declaration means none, even if a conventional
    // themes directory with a real ordinary palette exists. The held
    // manifest can be read, but the directory/leaf may not be probed.
    for ([_][]const u8{
        "{\"name\":\"owner-sibling\",\"pi\":{}}",
        "{\"name\":\"owner-sibling\",\"pi\":{\"skills\":[],\"prompts\":[]}}",
        "{\"name\":\"owner-sibling\",\"pi\":{\"themes\":[]}}",
        "{\"name\":\"owner-sibling\"}",
    }) |empty_manifest| {
        try Fixture.write(tmp.dir, sibling_root ++ "/package.json", empty_manifest);
        Probe.reset(false);
        Probe.allow_declared_palette = true;
        {
            var empty_resources = try resources.Snapshot.load(gpa, io, cwd, profile, resource_opts);
            defer empty_resources.deinit();
            try t.expectEqual(@as(usize, 0), Probe.total);
            var no_colors = try theme.Snapshot.init(gpa, io, theme_opts);
            defer no_colors.deinit();
            try Fixture.empty(&empty_resources, &no_colors);
            try t.expect(Probe.selected_ops > 0);
            try t.expectEqual(@as(usize, 0), Probe.palette_ops + Probe.denied + Probe.conventional_ops);
        }
        Probe.reset(false);
        Probe.allow_declared_palette = true;
        try t.expectEqual(.handled, try handle(ctx, "/reload"));
        try Fixture.empty(&snapshot, &themes);
        try t.expect(Probe.selected_ops > 0);
        try t.expectEqual(@as(usize, 0), Probe.palette_ops + Probe.denied + Probe.conventional_ops);
    }
    try t.expectEqualStrings(omitted_empty_markdown, try tmp.dir.readFileAlloc(plain, owner_path, a, .limited(16 * 1024)));
    try Fixture.write(tmp.dir, sibling_root ++ "/package.json", manifest);

    // Explicit empty themes (and unknown sibling identity) remain wholly
    // ineligible, not an implicit default. A disabled exact project row
    // also shadows an owner sibling with omitted themes.
    for ([_]Owner{
        .{ .source = portable, .skills = &.{}, .prompts = &.{}, .themes = &.{} },
        .{ .source = "../packages/unregistered-sibling", .themes = null },
    }) |entry| {
        _ = try Fixture.policy(a, tmp.dir, &.{entry});
        Probe.reset(true);
        try t.expectEqual(.handled, try handle(ctx, "/reload"));
        try Fixture.empty(&snapshot, &themes);
        try t.expectEqual(@as(usize, 0), Probe.total + Probe.denied + Probe.conventional_ops);
    }
    try Fixture.write(tmp.dir, owner_path, omitted_live);
    try Fixture.write(tmp.dir, project_registry, try std.json.Stringify.valueAlloc(a, [_]packages.Package{shadow}, .{ .emit_null_optional_fields = false }));
    Probe.reset(true);
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try Fixture.empty(&snapshot, &themes);
    try t.expectEqual(@as(usize, 0), Probe.total + Probe.denied + Probe.conventional_ops);

    try Fixture.write(tmp.dir, project_registry, "[]");
    Probe.reset(false);
    Probe.allow_declared_palette = true;
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try Fixture.omittedThemes(a, &snapshot, &themes, false);
    try t.expectEqualStrings("owner-sibling-keep-color", themes.registry.get().name);
    try t.expect(Probe.extra_palette_ops > 0);
    try t.expectEqual(@as(usize, 0), Probe.denied + Probe.conventional_ops);
    try t.expectEqualStrings(omitted_live, try tmp.dir.readFileAlloc(plain, owner_path, a, .limited(16 * 1024)));
    try t.expectEqualStrings(registry, try tmp.dir.readFileAlloc(plain, owner_registry, a, .limited(16 * 1024)));
    try t.expectEqualStrings("[]", try tmp.dir.readFileAlloc(plain, project_registry, a, .limited(16 * 1024)));
    try t.expectEqualStrings("{}", try tmp.dir.readFileAlloc(plain, project_settings, a, .limited(16 * 1024)));
    try t.expectEqualStrings(manifest, try tmp.dir.readFileAlloc(plain, sibling_root ++ "/package.json", a, .limited(16 * 1024)));
    // A registered descendant and a sibling are distinct even when the
    // selector tail is identical. Deny the previous sibling root and the
    // unregistered real descendant throughout this independent sequence.
    const child_root = profile_root ++ "/packages/local-global-pkg";
    const child_unknown = profile_root ++ "/packages/unregistered-sibling";
    for ([_][]const u8{ "/skills", "/prompts", "/palettes", "/themes" }) |subdir| {
        try tmp.dir.createDirPath(plain, try std.mem.concat(a, u8, &.{ child_root, subdir }));
    }
    try tmp.dir.createDirPath(plain, child_unknown);
    for ([_][]const u8{ "package.json", keep_skill, drop_skill, keep_prompt, drop_prompt, keep_palette, drop_palette, unlisted_palette, conventional_palette }) |leaf| {
        const old_leaf = try std.mem.concat(a, u8, &.{ sibling_root, "/", leaf });
        const child_leaf = try std.mem.concat(a, u8, &.{ child_root, "/", leaf });
        try Fixture.write(tmp.dir, child_leaf, try tmp.dir.readFileAlloc(plain, old_leaf, a, .limited(16 * 1024)));
    }
    const child: packages.Package = .{ .name = target.name, .path = try tmp.dir.realPathFileAlloc(plain, child_root, a) };
    const child_exact = try std.fmt.allocPrint(a, "path:{s}", .{child.path});
    const child_registry = try std.json.Stringify.valueAlloc(a, [_]packages.Package{ child, withheld, inside }, .{ .emit_null_optional_fields = false });
    try Fixture.write(tmp.dir, owner_registry, child_registry);
    Probe.target = child.path;
    Probe.withheld = target.path;
    Probe.unknown = try tmp.dir.realPathFileAlloc(plain, child_unknown, a);
    const child_portable = "packages/local-global-pkg";
    const child_native = "packages\\local-global-pkg";
    const children: []const []const u8 = if (builtin.os.tag == .windows) &.{ child_portable, child_native } else &.{child_portable};
    for (children) |identity| {
        inline for (.{ false, true }) |omit_themes| {
            _ = try Fixture.policy(a, tmp.dir, &.{.{ .source = identity, .themes = if (omit_themes) null else &.{keep_palette} }});
            Probe.reset(false);
            Probe.allow_declared_palette = omit_themes;
            {
                var initial = try resources.Snapshot.load(gpa, io, cwd, profile, resource_opts);
                defer initial.deinit();
                var colors = try theme.Snapshot.init(gpa, io, theme_opts);
                defer colors.deinit();
                if (omit_themes) try Fixture.omittedThemes(a, &initial, &colors, false) else try Fixture.check(a, &initial, &colors);
                try t.expect(Probe.selected_ops != 0 and Probe.denied + Probe.conventional_ops == 0);
            }
            Probe.reset(false);
            Probe.allow_declared_palette = omit_themes;
            try t.expectEqual(.handled, try handle(ctx, "/reload"));
            if (omit_themes) try Fixture.omittedThemes(a, &snapshot, &themes, false) else try Fixture.check(a, &snapshot, &themes);
            try t.expect(Probe.selected_ops != 0 and Probe.denied + Probe.conventional_ops == 0);
        }
    }
    const child_state = .{ .commands = snapshot.commands.ptr, .system = cfg.system_prompt.ptr, .context = cfg.context_prompt.ptr, .colors = themes.arena };
    for ([_]struct { entries: []const Owner, failure: anyerror }{
        .{ .entries = &.{ .{ .source = child_portable }, .{ .source = child_exact } }, .failure = error.DuplicateFilteredPackageSelection },
        .{ .entries = &.{ .{ .source = "./packages/local-global-pkg" }, .{ .source = child_portable } }, .failure = error.DuplicateFilteredPackageSelection },
        .{ .entries = &.{.{ .source = child_portable, .prompts = null }}, .failure = error.UnsupportedPackageSelectionSource },
        .{ .entries = &.{.{ .source = child_portable, .skills = null }}, .failure = error.UnsupportedPackageSelectionSource },
        .{ .entries = &.{.{ .source = "packages/nested\\local-global-pkg" }}, .failure = error.UnsupportedPackageSelectionSource },
        .{ .entries = &.{.{ .source = "packages/../local-global-pkg" }}, .failure = error.UnsupportedPackageSelectionSource },
    }) |bad| {
        _ = try Fixture.policy(a, tmp.dir, bad.entries);
        Probe.reset(true);
        try t.expectError(bad.failure, handle(ctx, "/reload"));
        try t.expect(Probe.total + Probe.denied + Probe.conventional_ops == 0);
        try t.expect(snapshot.commands.ptr == child_state.commands and cfg.system_prompt.ptr == child_state.system and cfg.context_prompt.ptr == child_state.context and themes.arena == child_state.colors);
        try Fixture.omittedThemes(a, &snapshot, &themes, false);
    }
    for ([_]Owner{
        .{ .source = child_portable, .skills = &.{}, .prompts = &.{}, .themes = &.{} },
        .{ .source = "packages/unregistered-sibling", .themes = null },
        .{ .source = "Packages/local-global-pkg", .themes = null },
    }) |no_candidate| {
        _ = try Fixture.policy(a, tmp.dir, &.{no_candidate});
        Probe.reset(true);
        try t.expectEqual(.handled, try handle(ctx, "/reload"));
        try Fixture.empty(&snapshot, &themes);
        try t.expect(Probe.total + Probe.denied + Probe.conventional_ops == 0);
    }
    var child_shadow = child;
    child_shadow.skills_enabled = false;
    child_shadow.prompts_enabled = false;
    const child_live = try Fixture.policy(a, tmp.dir, &.{.{ .source = child_portable, .themes = null }});
    // With just the former sibling row registered, the identical tail is
    // not a fallback. Nothing under either real package may be touched.
    try Fixture.write(tmp.dir, owner_registry, registry);
    Probe.reset(true);
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try Fixture.empty(&snapshot, &themes);
    try t.expect(Probe.total + Probe.denied + Probe.conventional_ops == 0);
    try Fixture.write(tmp.dir, owner_registry, child_registry);
    try Fixture.write(tmp.dir, project_registry, try std.json.Stringify.valueAlloc(a, [_]packages.Package{child_shadow}, .{ .emit_null_optional_fields = false }));
    Probe.reset(true);
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try Fixture.empty(&snapshot, &themes);
    try t.expect(Probe.total + Probe.denied + Probe.conventional_ops == 0);
    try Fixture.write(tmp.dir, project_registry, "[]");
    Probe.reset(false);
    Probe.allow_declared_palette = true;
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try Fixture.omittedThemes(a, &snapshot, &themes, false);
    try t.expect(Probe.extra_palette_ops > 0 and Probe.denied + Probe.conventional_ops == 0);
    try t.expectEqualStrings(child_live, try tmp.dir.readFileAlloc(plain, owner_path, a, .limited(16 * 1024)));
    try t.expectEqualStrings(child_registry, try tmp.dir.readFileAlloc(plain, owner_registry, a, .limited(16 * 1024)));
    try t.expectEqualStrings(manifest, try tmp.dir.readFileAlloc(plain, child_root ++ "/package.json", a, .limited(16 * 1024)));
}

test "plain registered project identities validate before both reload routes and keep last good" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    const resources = @import("resources.zig");
    const packages = @import("packages.zig");
    const keys = @import("../tui/keys.zig");

    tui_render.setSilent(true);
    defer tui_render.setSilent(false);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();

    const bundle = "m04-plain-registered";
    const held = "work/.pi/" ++ bundle;
    const legacy = "work/" ++ bundle;
    const other_root = "work/.pi/m04-plain-other";
    const prompt = "prompts/plain-picked.md";
    const denied = "prompts/plain-denied.md";
    const palette = "themes/plain-choice.json";
    const policy_path = "work/.pi/settings.json";
    const registry_path = "work/.pi/packages.json";
    const owner_path = "profile/settings.json";
    const binding_path = "profile/keybindings.json";
    const selected = "{\"packages\":[\"./" ++ bundle ++ "\"]}";

    const Fixture = struct {
        fn write(dir: Io.Dir, path: []const u8, data: []const u8) !void {
            try dir.writeFile(t.io, .{ .sub_path = path, .data = data });
        }

        fn registry(alloc: std.mem.Allocator, dir: Io.Dir, rows: []const packages.Package) !void {
            const raw = try std.json.Stringify.valueAlloc(alloc, rows, .{ .emit_null_optional_fields = false });
            try write(dir, registry_path, raw);
        }

        fn packageFiles(alloc: std.mem.Allocator, dir: Io.Dir, comptime root: []const u8, name: []const u8, color: u8, text: []const u8) !void {
            try dir.createDirPath(t.io, root ++ "/prompts");
            try dir.createDirPath(t.io, root ++ "/themes");
            const manifest = try std.fmt.allocPrint(alloc, "{{\"name\":\"{s}\",\"pi\":{{}}}}", .{name});
            try write(dir, root ++ "/package.json", manifest);
            try write(dir, root ++ "/" ++ prompt, text);
            try write(dir, root ++ "/" ++ denied, "Fictional excluded prompt.");
            const palette_raw = try std.json.Stringify.valueAlloc(alloc, .{ .name = "plain-choice", .colors = .{ .accent = color } }, .{});
            try write(dir, root ++ "/" ++ palette, palette_raw);
        }

        fn expectPrompt(alloc: std.mem.Allocator, snapshot: *const resources.Snapshot, expected: []const u8) !void {
            const expanded = (try snapshot.expand(alloc, "/plain-picked", "offline", "fixture")) orelse return error.TestUnexpectedResult;
            try t.expectEqualStrings(expected, expanded);
            try t.expect((try snapshot.expand(alloc, "/plain-denied", "offline", "fixture")) == null);
            const unrelated = (try snapshot.expand(alloc, "/plain-other", "offline", "fixture")) orelse return error.TestUnexpectedResult;
            try t.expectEqualStrings("Fictional unrelated prompt.", unrelated);
            try t.expect((try snapshot.expand(alloc, "/plain-other-hidden", "offline", "fixture")) == null);
        }
    };

    const Probe = struct {
        threadlocal var count: usize = 0;
        threadlocal var block = false;
        fn reset(refuse: bool) void {
            count = 0;
            block = refuse;
        }
        fn observe(path: []const u8) bool {
            const leaf = std.fs.path.basename(path);
            if (std.mem.eql(u8, leaf, bundle) or std.mem.eql(u8, leaf, "m04-plain-other") or
                std.mem.eql(u8, leaf, "package.json") or std.mem.startsWith(u8, leaf, "plain-"))
            {
                count += 1;
                return true;
            }
            return false;
        }
        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (observe(path) and block) return error.AccessDenied;
            return t.io.vtable.dirStatFile(userdata, dir, path, opts);
        }
        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (observe(path) and block) return error.AccessDenied;
            return t.io.vtable.dirOpenDir(userdata, dir, path, opts);
        }
    };

    try Fixture.packageFiles(a, tmp.dir, held, "plain-held", 42, "Held fictional plain prompt.");
    try Fixture.packageFiles(a, tmp.dir, legacy, "plain-legacy", 67, "Legacy fictional plain prompt.");
    try tmp.dir.createDirPath(plain, other_root ++ "/prompts");
    try tmp.dir.createDirPath(plain, other_root ++ "/palettes");
    try Fixture.write(tmp.dir, other_root ++ "/package.json", "{\"name\":\"plain-other\",\"pi\":{\"prompts\":[\"prompts/plain-other.md\",\"prompts/plain-other-hidden.md\"],\"themes\":[\"palettes/plain-other.json\",\"palettes/plain-other-hidden.json\"]}}");
    try Fixture.write(tmp.dir, other_root ++ "/prompts/plain-other.md", "Fictional unrelated prompt.");
    try Fixture.write(tmp.dir, other_root ++ "/palettes/plain-other.json", "{\"name\":\"plain-other\",\"colors\":{\"accent\":27}}");
    try Fixture.write(tmp.dir, other_root ++ "/prompts/plain-other-hidden.md", "Fictional typed-withheld prompt.");
    try Fixture.write(tmp.dir, other_root ++ "/palettes/plain-other-hidden.json", "{\"name\":\"plain-other-hidden\",\"colors\":{\"accent\":37}}");
    try tmp.dir.createDirPath(plain, "profile");
    try Fixture.write(tmp.dir, owner_path, "{\"autocompleteMaxVisible\":5}");
    try Fixture.write(tmp.dir, binding_path, "{\"app.message.copy\":\"f6\"}");
    try Fixture.write(tmp.dir, "work/.pi/SYSTEM.md", "First fictional plain system.");
    try Fixture.write(tmp.dir, policy_path, selected);

    const cwd = try tmp.dir.realPathFileAlloc(plain, "work", a);
    const profile = try tmp.dir.realPathFileAlloc(plain, "profile", a);
    const key_path = try std.fs.path.join(a, &.{ profile, "keybindings.json" });
    const held_row: packages.Package = .{
        .name = "plain-held",
        .path = try tmp.dir.realPathFileAlloc(plain, held, a),
        .excluded_prompts = &.{denied},
    };
    const legacy_row: packages.Package = .{
        .name = "plain-legacy",
        .path = try tmp.dir.realPathFileAlloc(plain, legacy, a),
        .excluded_prompts = &.{denied},
    };
    const other_row: packages.Package = .{
        .name = "plain-other",
        .path = try tmp.dir.realPathFileAlloc(plain, other_root, a),
    };
    const other_key = try std.fmt.allocPrint(a, "path:{s}", .{other_row.path});
    const other_typed = try std.json.Stringify.valueAlloc(a, .{
        .source = other_key,
        .prompts = [_][]const u8{"prompts/plain-other.md"},
        .themes = [_][]const u8{"palettes/plain-other.json"},
    }, .{});
    const mixed_valid = try std.fmt.allocPrint(a, "{{\"packages\":[\"./{s}\",{s}]}}", .{ bundle, other_typed });
    try Fixture.registry(a, tmp.dir, &.{ held_row, other_row });
    try Fixture.write(tmp.dir, policy_path, mixed_valid);
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenDir = Probe.openDir;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    Probe.reset(false);
    defer Probe.reset(false);

    const resource_options: resources.Options = .{
        .trusted = true,
        .no_context_files = true,
        .no_skills = true,
        .project_package_member_filters = true,
        .project_package_palette_filters = true,
        .no_default_append_system_prompt = true,
    };
    const options: theme.Snapshot.Options = .{
        .agent_dir = profile,
        .project_dir = cwd,
        .paths = &.{},
        .disabled = false,
        .package_themes = true,
        .project_package_palette_filters = true,
    };
    var snapshot = try resources.Snapshot.load(gpa, io, cwd, profile, resource_options);
    defer snapshot.deinit();
    var themes = try theme.Snapshot.init(gpa, io, options);
    defer themes.deinit();
    defer tui_render.setPalette(.{});
    try Fixture.expectPrompt(a, &snapshot, "Held fictional plain prompt.");
    try themes.registry.select("plain-other");
    try t.expectError(error.UnknownTheme, themes.registry.select("plain-other-hidden"));
    try themes.selectExplicitCli("plain-choice");
    try t.expectEqualStrings("\x1b[38;5;42m", themes.registry.get().accent);
    try t.expect(Probe.count > 0);

    var presentation = try settings_mod.LocalPresentation.stage(gpa, io, profile);
    const binding_source: keys.Source = .{ .profile = key_path };
    var bindings = try binding_source.load(gpa, io);
    var sess = try session_mod.Session.init(gpa, "m04-plain-identity-reload", cwd);
    defer sess.deinit();
    var model: ?[]const u8 = null;
    var provider: ?[]const u8 = null;
    var model_owned = false;
    var owned_system: ?[]u8 = try snapshot.systemPrompt(gpa, null);
    defer if (owned_system) |value| gpa.free(value);
    var owned_context: ?[]u8 = try gpa.dupe(u8, snapshot.context_prompt);
    defer if (owned_context) |value| gpa.free(value);
    var cfg = @import("../agent/loop.zig").AgentConfig{ .system_prompt = owned_system.?, .context_prompt = owned_context.? };
    var live: LiveState = .{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .agent_dir = profile,
        .trust_project = true,
        .snapshot = &snapshot,
        .agent_cfg = &cfg,
        .owned_system = &owned_system,
        .owned_context = &owned_context,
        .model_display = &model,
        .model_display_owned = &model_owned,
    };
    const ctx: SlashContext = .{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .sess = &sess,
        .session_dir = null,
        .agent_dir = profile,
        .model = &model,
        .provider = &provider,
        .settings_text = "",
        .live = &live,
        .themes = &themes,
        .local_presentation = &presentation,
        .local_fullscreen = true,
        .bindings = &bindings,
        .keybindings_source = binding_source,
    };

    // A unique compatibility CWD registration is still admitted on reload.
    try Fixture.registry(a, tmp.dir, &.{ legacy_row, other_row });
    Probe.reset(false);
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try Fixture.expectPrompt(a, &snapshot, "Legacy fictional plain prompt.");
    try t.expectEqualStrings("plain-choice", themes.cli_selection.?);
    try t.expectEqualStrings("\x1b[38;5;67m", themes.registry.get().accent);
    try t.expect(Probe.count > 0);
    const old_commands = snapshot.commands.ptr;
    const old_system = cfg.system_prompt.ptr;
    const old_context = cfg.context_prompt.ptr;
    const old_arena = themes.arena;
    const old_presentation = presentation;
    const old_bindings = bindings;

    const key = try std.fmt.allocPrint(a, "path:{s}", .{legacy_row.path});
    const typed = try std.json.Stringify.valueAlloc(a, .{ .source = key, .prompts = [_][]const u8{prompt} }, .{});
    const before_typed = try std.fmt.allocPrint(a, "{{\"packages\":[\"./{s}\",{s}]}}", .{ bundle, typed });
    const after_typed = try std.fmt.allocPrint(a, "{{\"packages\":[{s},\"./{s}\"]}}", .{ typed, bundle });
    const trials = [_]struct { rows: []const packages.Package, raw: []const u8, failure: anyerror }{
        .{ .rows = &.{ held_row, legacy_row, other_row }, .raw = selected, .failure = error.AmbiguousProjectPackageMemberSource },
        .{ .rows = &.{ legacy_row, held_row, other_row }, .raw = selected, .failure = error.AmbiguousProjectPackageMemberSource },
        .{ .rows = &.{ legacy_row, other_row }, .raw = "{\"packages\":[\"./" ++ bundle ++ "\",\"./" ++ bundle ++ "\"]}", .failure = error.DuplicateProjectPackageMemberSource },
        .{ .rows = &.{ legacy_row, other_row }, .raw = before_typed, .failure = error.DuplicateProjectPackageMemberSource },
        .{ .rows = &.{ legacy_row, other_row }, .raw = after_typed, .failure = error.DuplicateProjectPackageMemberSource },
        .{ .rows = &.{other_row}, .raw = selected, .failure = error.UnregisteredProjectPackageMemberSource },
        .{ .rows = &.{}, .raw = selected, .failure = error.UnregisteredProjectPackageMemberSource },
    };
    try Fixture.write(tmp.dir, owner_path, "{\"autocompleteMaxVisible\":9}");
    try Fixture.write(tmp.dir, binding_path, "{\"app.message.copy\":\"ctrl+x\"}");
    try Fixture.write(tmp.dir, "work/.pi/SYSTEM.md", "Fresh fictional plain system.");
    for (trials) |trial| {
        try Fixture.registry(a, tmp.dir, trial.rows);
        try Fixture.write(tmp.dir, policy_path, trial.raw);
        Probe.reset(true);
        try t.expectError(trial.failure, handle(ctx, "/reload"));
        try t.expectEqual(@as(usize, 0), Probe.count);
        try t.expect(snapshot.commands.ptr == old_commands and cfg.system_prompt.ptr == old_system and cfg.context_prompt.ptr == old_context);
        try t.expect(themes.arena == old_arena);
        try t.expect(std.meta.eql(presentation, old_presentation));
        try t.expect(std.meta.eql(bindings, old_bindings));
        try Fixture.expectPrompt(a, &snapshot, "Legacy fictional plain prompt.");
        try t.expectEqualStrings("plain-choice", themes.cli_selection.?);
        try t.expectEqualStrings("\x1b[38;5;67m", themes.registry.get().accent);
    }

    // Palette-only must reject the same identities (including an inactive
    // Markdown typed list) before loading any registered package contents.
    var no_markdown = resource_options;
    no_markdown.no_prompt_templates = true;
    var empty = try resources.Snapshot.load(gpa, io, cwd, profile, no_markdown);
    defer empty.deinit();
    live.snapshot = &empty;
    for (trials) |trial| {
        try Fixture.registry(a, tmp.dir, trial.rows);
        try Fixture.write(tmp.dir, policy_path, trial.raw);
        Probe.reset(true);
        try t.expectError(trial.failure, handle(ctx, "/reload"));
        try t.expectEqual(@as(usize, 0), Probe.count);
        try t.expect(themes.arena == old_arena and cfg.system_prompt.ptr == old_system and cfg.context_prompt.ptr == old_context);
        try t.expectEqual(@as(usize, 0), empty.commands.len);
        try t.expect(std.meta.eql(presentation, old_presentation) and std.meta.eql(bindings, old_bindings));
    }
    live.snapshot = &snapshot;

    // Markdown-only startup checks the same registry identity. Neither
    // disabled categories nor the untrusted path acquire package access.
    try Fixture.registry(a, tmp.dir, &.{ held_row, legacy_row, other_row });
    try Fixture.write(tmp.dir, policy_path, selected);
    var markdown_only = resource_options;
    markdown_only.project_package_palette_filters = false;
    Probe.reset(true);
    try t.expectError(error.AmbiguousProjectPackageMemberSource, resources.Snapshot.load(gpa, io, cwd, profile, markdown_only));
    try t.expectEqual(@as(usize, 0), Probe.count);
    var untrusted = markdown_only;
    untrusted.trusted = false;
    var isolated = try resources.Snapshot.load(gpa, io, cwd, profile, untrusted);
    defer isolated.deinit();
    try t.expectEqual(@as(usize, 0), isolated.commands.len);
    try t.expectEqual(@as(usize, 0), Probe.count);

    // A malformed settings generation fails without discarding any staged
    // state; a disabled exact registration still conveys no access.
    try Fixture.registry(a, tmp.dir, &.{ held_row, other_row });
    try Fixture.write(tmp.dir, policy_path, "{#");
    Probe.reset(true);
    try t.expectError(error.SyntaxError, handle(ctx, "/reload"));
    try t.expectEqual(@as(usize, 0), Probe.count);
    try t.expect(snapshot.commands.ptr == old_commands and themes.arena == old_arena);
    try t.expect(cfg.system_prompt.ptr == old_system and cfg.context_prompt.ptr == old_context);
    try t.expect(std.meta.eql(presentation, old_presentation) and std.meta.eql(bindings, old_bindings));

    var disabled = held_row;
    disabled.skills_enabled = false;
    disabled.prompts_enabled = false;
    try Fixture.registry(a, tmp.dir, &.{disabled});
    try Fixture.write(tmp.dir, policy_path, selected);
    Probe.reset(true);
    var no_package_markdown = try resources.Snapshot.load(gpa, io, cwd, profile, markdown_only);
    defer no_package_markdown.deinit();
    var no_package_palettes = try theme.Snapshot.init(gpa, io, options);
    defer no_package_palettes.deinit();
    try t.expectEqual(@as(usize, 0), no_package_markdown.commands.len);
    try t.expectError(error.UnknownTheme, no_package_palettes.registry.select("plain-choice"));
    try t.expectEqual(@as(usize, 0), Probe.count);

    // A valid reload subsequently restores the held row and commits all
    // staged generations rather than leaving the failed edits half-applied.
    try Fixture.registry(a, tmp.dir, &.{ held_row, other_row });
    try Fixture.write(tmp.dir, policy_path, mixed_valid);
    Probe.reset(false);
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try Fixture.expectPrompt(a, &snapshot, "Held fictional plain prompt.");
    try t.expectEqualStrings("\x1b[38;5;42m", themes.registry.get().accent);
    try t.expectError(error.UnknownTheme, themes.registry.select("plain-other-hidden"));
    try t.expect(std.mem.indexOf(u8, cfg.system_prompt, "Fresh fictional plain system.") != null);
    try t.expectEqual(@as(usize, 9), presentation.autocomplete_max_visible);
    try t.expect(bindings.copiesMessage(.@"ctrl+x") and !bindings.copiesMessage(.f6));
}

test "foreground reload binds typed Markdown to the registered manifest before member probes" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    tui_render.setSilent(true);
    defer tui_render.setSilent(false);

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var fixed: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = fixed[0..try tmp.dir.realPath(plain, &fixed)];
    const cwd = try std.fs.path.join(a, &.{ root, "project" });
    const profile = try std.fs.path.join(a, &.{ root, "profile" });
    const package_path = try std.fs.path.join(a, &.{ profile, "pkg" });
    const packages = @import("packages.zig");

    const Probe = struct {
        threadlocal var refuse = false;
        threadlocal var stats: [2]usize = .{ 0, 0 };
        threadlocal var opens: [2]usize = .{ 0, 0 };

        fn member(path: []const u8) ?usize {
            const leaf = std.fs.path.basename(path);
            if (std.mem.eql(u8, leaf, "binding-selected-skill.md")) return 0;
            if (std.mem.eql(u8, leaf, "binding-selected-prompt.md")) return 1;
            return null;
        }
        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (member(path)) |i| {
                stats[i] += 1;
                if (refuse) return error.AccessDenied;
            }
            return std.testing.io.vtable.dirStatFile(userdata, dir, path, opts);
        }
        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (member(path)) |i| {
                opens[i] += 1;
                if (refuse) return error.AccessDenied;
            }
            return std.testing.io.vtable.dirOpenFile(userdata, dir, path, opts);
        }
        fn reset(block: bool) void {
            refuse = block;
            stats = .{ 0, 0 };
            opens = .{ 0, 0 };
        }
    };

    for ([_][]const u8{ "project", "profile/pkg/skills", "profile/pkg/prompts" }) |path|
        try tmp.dir.createDirPath(plain, path);
    const registered: packages.Package = .{ .name = "binding-fixture", .path = package_path };
    try tmp.dir.writeFile(plain, .{
        .sub_path = "profile/packages.json",
        .data = try std.json.Stringify.valueAlloc(a, [_]packages.Package{registered}, .{ .emit_null_optional_fields = false }),
    });
    const declared = "\"pi\":{\"skills\":[\"skills/binding-selected-skill.md\"],\"prompts\":[\"prompts/binding-selected-prompt.md\"]}}";
    const accepted_manifest = "{\"name\":\"binding-fixture\"," ++ declared;
    const renamed_manifest = "{\"name\":\"renamed-fixture\"," ++ declared;
    const manifest_path = "profile/pkg/package.json";
    const prompt_path = "profile/pkg/prompts/binding-selected-prompt.md";
    try tmp.dir.writeFile(plain, .{ .sub_path = manifest_path, .data = accepted_manifest });
    try tmp.dir.writeFile(plain, .{
        .sub_path = "profile/pkg/skills/binding-selected-skill.md",
        .data = "---\ndescription: synthetic binding skill\n---\nowned fiction",
    });
    try tmp.dir.writeFile(plain, .{ .sub_path = prompt_path, .data = "fictional old prompt" });
    try tmp.dir.writeFile(plain, .{
        .sub_path = "profile/settings.json",
        .data = "{\"packages\":[{\"source\":\"./pkg\",\"skills\":[\"skills/binding-selected-skill.md\"],\"prompts\":[\"prompts/binding-selected-prompt.md\"]}]}",
    });

    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.open;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    Probe.reset(false);
    defer Probe.reset(false);
    var snap = try @import("resources.zig").Snapshot.load(gpa, io, cwd, profile, .{
        .no_context_files = true,
        .skill_reader = .read,
    });
    defer snap.deinit();
    var themes = try theme.Snapshot.init(gpa, io, .{
        .agent_dir = profile,
        .project_dir = null,
        .paths = &.{},
        .disabled = false,
        .package_themes = false,
    });
    defer themes.deinit();
    defer tui_render.setPalette(.{});

    var sess = try session_mod.Session.init(gpa, "package-binding-reload", cwd);
    defer sess.deinit();
    var model: ?[]const u8 = null;
    var provider: ?[]const u8 = null;
    var model_owned = false;
    var owned_sys: ?[]u8 = try snap.systemPrompt(gpa, null);
    defer if (owned_sys) |bytes| gpa.free(bytes);
    var owned_ctx: ?[]u8 = null;
    defer if (owned_ctx) |bytes| gpa.free(bytes);
    var cfg = @import("../agent/loop.zig").AgentConfig{ .system_prompt = owned_sys.?, .context_prompt = snap.context_prompt };
    var live = live_state.LiveState{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .agent_dir = profile,
        .snapshot = &snap,
        .agent_cfg = &cfg,
        .owned_system = &owned_sys,
        .owned_context = &owned_ctx,
        .model_display = &model,
        .model_display_owned = &model_owned,
    };
    const ctx = SlashContext{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .sess = &sess,
        .session_dir = null,
        .agent_dir = profile,
        .model = &model,
        .provider = &provider,
        .settings_text = "",
        .trust_project = false,
        .live = &live,
        .themes = &themes,
    };
    const initial_system = try a.dupe(u8, cfg.system_prompt);
    try t.expectEqual(@as(usize, 2), snap.commands.len);
    try t.expectEqualStrings("skill:binding-selected-skill", snap.commands[0].name);
    try t.expectEqualStrings("binding-selected-prompt", snap.commands[1].name);
    try t.expectEqualStrings("fictional old prompt", snap.templates[0].content);

    try tmp.dir.writeFile(plain, .{ .sub_path = manifest_path, .data = renamed_manifest });
    try tmp.dir.writeFile(plain, .{ .sub_path = prompt_path, .data = "fictional renewed prompt" });
    Probe.reset(true);
    try t.expectError(error.PackageNameChanged, handle(ctx, "/reload"));
    try t.expectEqualSlices(usize, &.{ 0, 0 }, &Probe.stats);
    try t.expectEqualSlices(usize, &.{ 0, 0 }, &Probe.opens);
    try t.expectEqualStrings(initial_system, cfg.system_prompt);
    try t.expectEqual(@as(usize, 2), snap.commands.len);
    try t.expectEqualStrings("skill:binding-selected-skill", snap.commands[0].name);
    try t.expectEqualStrings("binding-selected-prompt", snap.commands[1].name);
    try t.expectEqualStrings("fictional old prompt", snap.templates[0].content);

    try tmp.dir.writeFile(plain, .{ .sub_path = manifest_path, .data = accepted_manifest });
    Probe.reset(false);
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    for (Probe.stats, Probe.opens) |stats, opens| try t.expect(stats > 0 and opens > 0);
    try t.expectEqual(@as(usize, 2), snap.commands.len);
    try t.expectEqualStrings("fictional renewed prompt", snap.templates[0].content);
}

test "foreground reload reapplies typed package filters without probing excluded prompts" {
    const t = std.testing;
    const gpa = t.allocator;
    const plain = t.io;
    tui_render.setSilent(true);
    defer tui_render.setSilent(false);

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var fixed: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = fixed[0..try tmp.dir.realPath(plain, &fixed)];
    const cwd = try std.fs.path.join(a, &.{ root, "project" });
    const profile = try std.fs.path.join(a, &.{ root, "profile" });
    const package_path = try std.fs.path.join(a, &.{ profile, "pkg" });
    const resource_mod = @import("resources.zig");
    const package_mod = @import("packages.zig");

    const Probe = struct {
        threadlocal var excluded_stats: usize = 0;
        threadlocal var excluded_opens: usize = 0;
        threadlocal var package_directory: []const u8 = "";
        threadlocal var palette_directory: []const u8 = "";

        fn excluded(path: []const u8) bool {
            return std.mem.eql(u8, std.fs.path.basename(path), "excluded-missing.md");
        }
        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (excluded(path)) {
                excluded_stats += 1;
                return error.AccessDenied;
            }
            return std.testing.io.vtable.dirStatFile(userdata, dir, path, opts);
        }
        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (excluded(path)) {
                excluded_opens += 1;
                return error.AccessDenied;
            }
            const delegated = std.testing.io;
            var file = try delegated.vtable.dirOpenFile(userdata, dir, path, opts);
            const target = @import("builtin");
            if (comptime target.os.tag == .windows and std.mem.eql(u8, target.zig_version_string, "0.16.0")) {
                const threaded = Io.Threaded.global_single_threaded.io().vtable;
                const native_delegate = delegated.vtable.dirOpenFile == threaded.dirOpenFile and
                    delegated.vtable.fileReadPositional == threaded.fileReadPositional and userdata == delegated.userdata;
                if (native_delegate and opts.mode == .read_only and !opts.allow_directory and !opts.follow_symlinks and opts.resolve_beneath) {
                    const expected = if (std.mem.eql(u8, path, "package.json"))
                        package_directory
                    else if (std.mem.eql(u8, path, "old.json") or std.mem.eql(u8, path, "new.json"))
                        palette_directory
                    else
                        return file;
                    if (expected.len == 0 or dir.handle == Io.Dir.cwd().handle) return file;
                    var held_path: [Io.Dir.max_path_bytes]u8 = undefined;
                    const len = dir.realPath(delegated, &held_path) catch return file;
                    // This decorator retains native positional reads. Return
                    // the actual mode of these already admitted native handles.
                    if (std.mem.eql(u8, expected, held_path[0..len])) file.flags.nonblocking = true;
                }
            }
            return file;
        }
    };

    for ([_][]const u8{ "project", "profile/pkg/skills", "profile/pkg/prompts", "profile/pkg/palettes" }) |path|
        try tmp.dir.createDirPath(plain, path);
    const registered = package_mod.Package{
        .name = "reload-fixture",
        .path = package_path,
        .excluded_prompts = &.{"prompts/excluded-missing.md"},
    };
    try tmp.dir.writeFile(plain, .{
        .sub_path = "profile/packages.json",
        .data = try std.json.Stringify.valueAlloc(a, [_]package_mod.Package{registered}, .{ .emit_null_optional_fields = false }),
    });
    const files = [_]struct { path: []const u8, body: []const u8 }{
        .{ .path = "profile/pkg/package.json", .body = "{\"name\":\"reload-fixture\",\"pi\":{\"skills\":[\"skills/old-skill.md\",\"skills/new-skill.md\"],\"prompts\":[\"prompts/old-prompt.md\",\"prompts/new-prompt.md\",\"./prompts/excluded-missing.md\"],\"themes\":[\"palettes/old.json\",\"palettes/new.json\"]}}" },
        .{ .path = "profile/pkg/skills/old-skill.md", .body = "---\ndescription: old fictional skill\n---\nold skill body" },
        .{ .path = "profile/pkg/skills/new-skill.md", .body = "---\ndescription: new fictional skill\n---\nnew skill body" },
        .{ .path = "profile/pkg/prompts/old-prompt.md", .body = "old fictional prompt" },
        .{ .path = "profile/pkg/prompts/new-prompt.md", .body = "new fictional prompt" },
        .{ .path = "profile/pkg/palettes/old.json", .body = "{\"name\":\"old-fixture-palette\",\"colors\":{\"accent\":25}}" },
        .{ .path = "profile/pkg/palettes/new.json", .body = "{\"name\":\"new-fixture-palette\",\"colors\":{\"accent\":26}}" },
        .{ .path = "profile/settings.json", .body = "{\"packages\":[{\"source\":\"./pkg\",\"skills\":[\"skills/old-skill.md\"],\"prompts\":[\"prompts/old-prompt.md\"],\"themes\":[\"palettes/old.json\"]}]}" },
    };
    for (files) |file| try tmp.dir.writeFile(plain, .{ .sub_path = file.path, .data = file.body });

    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.open;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    const palette_path = try std.fs.path.join(a, &.{ package_path, "palettes" });
    Probe.excluded_stats = 0;
    Probe.excluded_opens = 0;
    Probe.package_directory = package_path;
    Probe.palette_directory = palette_path;
    defer {
        Probe.excluded_stats = 0;
        Probe.excluded_opens = 0;
        Probe.package_directory = "";
        Probe.palette_directory = "";
    }
    var snap = try resource_mod.Snapshot.load(gpa, io, cwd, profile, .{
        .no_context_files = true,
        .skill_reader = .read,
    });
    defer snap.deinit();
    var themes = try theme.Snapshot.init(gpa, io, .{
        .agent_dir = profile,
        .project_dir = null,
        .paths = &.{},
        .disabled = false,
        .package_themes = true,
    });
    defer themes.deinit();
    defer tui_render.setPalette(.{});

    var sess = try session_mod.Session.init(gpa, "package-reload-fixture", cwd);
    defer sess.deinit();
    var model: ?[]const u8 = null;
    var provider: ?[]const u8 = null;
    var model_owned = false;
    var owned_sys: ?[]u8 = try snap.systemPrompt(gpa, null);
    defer if (owned_sys) |bytes| gpa.free(bytes);
    var owned_ctx: ?[]u8 = null;
    defer if (owned_ctx) |bytes| gpa.free(bytes);
    var config = @import("../agent/loop.zig").AgentConfig{ .system_prompt = owned_sys.?, .context_prompt = snap.context_prompt };
    var live = live_state.LiveState{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .agent_dir = profile,
        .snapshot = &snap,
        .agent_cfg = &config,
        .owned_system = &owned_sys,
        .owned_context = &owned_ctx,
        .model_display = &model,
        .model_display_owned = &model_owned,
    };
    const ctx = SlashContext{
        .gpa = gpa,
        .io = io,
        .cwd = cwd,
        .sess = &sess,
        .session_dir = null,
        .agent_dir = profile,
        .model = &model,
        .provider = &provider,
        .settings_text = "",
        .trust_project = false,
        .live = &live,
        .themes = &themes,
    };
    try t.expectEqual(.handled, try handle(ctx, "/theme old-fixture-palette"));
    try t.expectEqual(@as(usize, 2), snap.commands.len);
    try t.expectEqualStrings("skill:old-skill", snap.commands[0].name);
    try t.expectEqualStrings("old-prompt", snap.commands[1].name);
    try t.expect(std.mem.indexOf(u8, config.system_prompt, "<name>old-skill</name>") != null);

    // A typed list cannot re-enable the registry's excluded declaration;
    // its missing file must not be probed even when explicitly in the list.
    try tmp.dir.writeFile(plain, .{
        .sub_path = "profile/settings.json",
        .data = "{\"packages\":[{\"source\":\"./pkg\",\"skills\":[\"skills/new-skill.md\"],\"prompts\":[\"prompts/new-prompt.md\",\"prompts/excluded-missing.md\"],\"themes\":[\"palettes/new.json\"]}]}",
    });
    try t.expectEqual(.handled, try handle(ctx, "/reload"));
    try t.expectEqual(@as(usize, 2), snap.commands.len);
    try t.expectEqualStrings("skill:new-skill", snap.commands[0].name);
    try t.expectEqualStrings("new-prompt", snap.commands[1].name);
    try t.expectEqualStrings("new fictional prompt", snap.templates[0].content);
    try t.expect(std.mem.indexOf(u8, config.system_prompt, "<name>new-skill</name>") != null);
    try t.expect(std.mem.indexOf(u8, config.system_prompt, "<name>old-skill</name>") == null);
    try t.expectError(error.UnknownTheme, themes.registry.select("old-fixture-palette"));
    try t.expectEqual(.handled, try handle(ctx, "/theme new-fixture-palette"));

    try tmp.dir.writeFile(plain, .{
        .sub_path = "profile/settings.json",
        .data = "{\"packages\":[{\"source\":\"./pkg\",\"prompts\":false,\"themes\":[]}]}",
    });
    try t.expectError(error.InvalidPackagePromptFilter, handle(ctx, "/reload"));
    try t.expectEqual(@as(usize, 2), snap.commands.len);
    try t.expectEqualStrings("skill:new-skill", snap.commands[0].name);
    try t.expectEqualStrings("new fictional prompt", snap.templates[0].content);
    try t.expect(std.mem.indexOf(u8, config.system_prompt, "<name>new-skill</name>") != null);
    try t.expectEqualStrings("new-fixture-palette", themes.registry.get().name);
    try t.expectEqual(@as(usize, 0), Probe.excluded_stats);
    try t.expectEqual(@as(usize, 0), Probe.excluded_opens);
}

test "foreground project package member policy narrows only trusted registered Markdown across reload" {
    const t = std.testing;
    const plain = t.io;
    const resource_mod = @import("resources.zig");
    const package_mod = @import("packages.zig");
    const args = @import("args.zig");
    const flag = "--project-package-member-filters";
    tui_render.setSilent(true);
    defer tui_render.setSilent(false);

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const trust_only = try args.parseArgs(a, &.{ "pi", "-i", "--approve" });
    const opted = try args.parseArgs(a, &.{ "pi", "-i", "--approve", flag });
    const untrusted = try args.parseArgs(a, &.{ "pi", "--interactive", "--no-approve", flag });
    const literal = try args.parseArgs(a, &.{ "pi", "-i", "--", flag });
    try t.expect(!trust_only.project_package_member_filters and opted.project_package_member_filters);
    try t.expect(untrusted.project_package_member_filters and !(untrusted.approve orelse false));
    try t.expect(!literal.project_package_member_filters);
    try t.expectEqualStrings(flag, literal.messages.items[0]);
    try t.expectError(error.ProjectPackageMemberFiltersRequireInteractive, args.parseArgs(a, &.{ "pi", flag }));
    try t.expectError(error.ProjectPackageMemberFiltersRequireInteractive, args.parseArgs(a, &.{ "pi", "--mode", "rpc", flag }));
    try t.expectError(error.ProjectPackageMemberFiltersRequireInteractive, args.parseArgs(a, &.{ "pi", "--mode", "json", flag }));
    try t.expectError(error.ProjectPackageMemberFiltersRequireInteractive, args.parseArgs(a, &.{ "pi", "-p", flag, "offline" }));

    const Fixture = struct {
        const Row = struct {
            source: []const u8,
            skills: ?[]const []const u8 = null,
            prompts: ?[]const []const u8 = null,
        };
        fn config(alloc: std.mem.Allocator, rows: []const Row) ![]const u8 {
            return std.json.Stringify.valueAlloc(alloc, .{ .packages = rows }, .{ .emit_null_optional_fields = false });
        }
        fn identity(dir: Io.Dir, io: Io, alloc: std.mem.Allocator, path: []const u8) ![]const u8 {
            const opened = try dir.openDir(io, path, .{ .follow_symlinks = false });
            defer opened.close(io);
            var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
            const used = try opened.realPath(io, &buffer);
            return alloc.dupe(u8, buffer[0..used]);
        }
        fn options(cli: args.Args) resource_mod.Options {
            return .{
                .trusted = cli.approve orelse false,
                .project_package_member_filters = cli.project_package_member_filters,
                .no_context_files = true,
                .skill_reader = .read,
            };
        }
        fn command(snap: resource_mod.Snapshot, name: []const u8) ?resource_mod.Command {
            for (snap.commands) |row| if (std.mem.eql(u8, name, row.name)) return row;
            return null;
        }
        fn twins(snap: resource_mod.Snapshot) !void {
            const p = command(snap, "project-twin") orelse return error.MissingProjectTwin;
            const u = command(snap, "personal-twin") orelse return error.MissingPersonalTwin;
            try t.expectEqualStrings("project", p.sourceInfo.scope);
            try t.expectEqualStrings("user", u.sourceInfo.scope);
            try t.expectEqualStrings(p.sourceInfo.source, u.sourceInfo.source);
        }
    };

    for ([_][]const u8{ "work/.pi", "profile", "bound-shared/skills", "bound-shared/prompts", "project-copy/prompts", "personal-copy/prompts", "unregistered-control" }) |name|
        try tmp.dir.createDirPath(plain, name);
    const cwd = try Fixture.identity(tmp.dir, plain, a, "work");
    const profile = try Fixture.identity(tmp.dir, plain, a, "profile");
    const shared = try Fixture.identity(tmp.dir, plain, a, "bound-shared");
    const project_scope = try Fixture.identity(tmp.dir, plain, a, "work/.pi");
    const twin_project = try Fixture.identity(tmp.dir, plain, a, "project-copy");
    const twin_personal = try Fixture.identity(tmp.dir, plain, a, "personal-copy");
    const unknown = try Fixture.identity(tmp.dir, plain, a, "unregistered-control");
    const label = try std.fmt.allocPrint(a, "path:{s}", .{shared});
    const other_label = try std.fmt.allocPrint(a, "path:{s}", .{unknown});
    const personal_label = try std.fmt.allocPrint(a, "path:{s}", .{twin_personal});
    const personal_row: package_mod.Package = .{ .name = "shared-fixture", .path = shared };
    var project_row = personal_row;
    project_row.excluded_prompts = &.{"prompts/policy-registry-denied.md"};
    const user_registry = try std.json.Stringify.valueAlloc(a, [_]package_mod.Package{ personal_row, .{ .name = "same-display", .path = twin_personal } }, .{ .emit_null_optional_fields = false });
    const project_registry = try std.json.Stringify.valueAlloc(a, [_]package_mod.Package{ project_row, .{ .name = "same-display", .path = twin_project } }, .{ .emit_null_optional_fields = false });
    const settings_path = "work/.pi/settings.json";
    const manifest_path = "bound-shared/package.json";
    const manifest = "{\"name\":\"shared-fixture\",\"pi\":{\"skills\":[\"skills/policy-first-skill.md\",\"skills/policy-other-skill.md\"],\"prompts\":[\"prompts/policy-picked.md\",\"prompts/policy-replacement.md\",\"./prompts/policy-registry-denied.md\"]}}";
    for ([_]struct { sub_path: []const u8, data: []const u8 }{
        .{ .sub_path = "profile/packages.json", .data = user_registry },
        .{ .sub_path = "work/.pi/packages.json", .data = project_registry },
        .{ .sub_path = manifest_path, .data = manifest },
        .{ .sub_path = "bound-shared/skills/policy-first-skill.md", .data = "---\ndescription: selected fictional skill\n---\nFirst fictional skill." },
        .{ .sub_path = "bound-shared/skills/policy-other-skill.md", .data = "---\ndescription: second fictional skill\n---\nOther fictional skill." },
        .{ .sub_path = "bound-shared/prompts/policy-picked.md", .data = "---\ndescription: selected fictional prompt\n---\nFirst fictional prompt $1." },
        .{ .sub_path = "bound-shared/prompts/policy-replacement.md", .data = "---\ndescription: replacement fictional prompt\n---\nSecond fictional prompt $1." },
        .{ .sub_path = "bound-shared/prompts/policy-registry-denied.md", .data = "Fixture excluded at the registry." },
        .{ .sub_path = "bound-shared/prompts/policy-undeclared.md", .data = "Fixture absent from the manifest." },
        .{ .sub_path = "project-copy/package.json", .data = "{\"name\":\"same-display\"}" },
        .{ .sub_path = "project-copy/prompts/project-twin.md", .data = "Distinct project package." },
        .{ .sub_path = "personal-copy/package.json", .data = "{\"name\":\"same-display\"}" },
        .{ .sub_path = "personal-copy/prompts/personal-twin.md", .data = "Distinct personal package." },
        .{ .sub_path = "work/policy-picked.md", .data = "Explicit fictional override." },
        .{ .sub_path = "unregistered-control/package.json", .data = "No registration is allowed to read this." },
    }) |file| try tmp.dir.writeFile(plain, .{ .sub_path = file.sub_path, .data = file.data });

    const Probe = struct {
        const Phase = enum { baseline, no_trust, first, missing, replacement, invalid, empty };
        threadlocal var phase: Phase = .baseline;
        threadlocal var project: []const u8 = "";
        threadlocal var package_root: []const u8 = "";
        threadlocal var skills_dir: []const u8 = "";
        threadlocal var prompts_dir: []const u8 = "";
        threadlocal var stats: usize = 0;
        threadlocal var opens: usize = 0;
        threadlocal var held_opens: usize = 0;

        fn is(name: []const u8, expected: []const u8) bool {
            return std.mem.eql(u8, name, expected);
        }
        fn inside(dir: Io.Dir, path: []const u8, parent: []const u8) bool {
            if (std.fs.path.isAbsolute(path)) return is(std.fs.path.dirname(path) orelse "", parent);
            if (dir.handle == Io.Dir.cwd().handle) return false;
            var actual: [Io.Dir.max_path_bytes]u8 = undefined;
            const used = dir.realPath(std.testing.io, &actual) catch return false;
            return is(actual[0..used], parent);
        }
        fn deny(dir: Io.Dir, path: []const u8) bool {
            const leaf = std.fs.path.basename(path);
            if (is(leaf, "unregistered-control")) return true;
            if (phase == .no_trust)
                return (is(leaf, "settings.json") or is(leaf, "packages.json")) and inside(dir, path, project);
            if (phase == .baseline) return false;
            const skill = is(leaf, "policy-first-skill.md") or is(leaf, "policy-other-skill.md");
            const first_prompt = is(leaf, "policy-picked.md") and phase != .empty;
            const later_prompt = is(leaf, "policy-replacement.md");
            const shared_manifest_probe = is(leaf, "package.json") and inside(dir, path, package_root);
            if (is(leaf, "policy-undeclared.md") or is(leaf, "policy-registry-denied.md")) return true;
            return switch (phase) {
                .baseline, .no_trust => unreachable,
                .first => is(leaf, "policy-other-skill.md") or later_prompt,
                .missing => first_prompt,
                .replacement => skill or first_prompt,
                .invalid => skill or first_prompt or later_prompt,
                .empty => shared_manifest_probe or is(leaf, "bound-shared") or skill or later_prompt,
            };
        }
        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            if (deny(dir, path)) {
                stats += 1;
                return error.AccessDenied;
            }
            return std.testing.io.vtable.dirStatFile(userdata, dir, path, options);
        }
        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (deny(dir, path)) {
                opens += 1;
                return error.AccessDenied;
            }
            const leaf = std.fs.path.basename(path);
            if (phase == .first and (is(leaf, "policy-picked.md") or is(leaf, "policy-first-skill.md"))) {
                const expected = if (is(leaf, "policy-picked.md")) prompts_dir else skills_dir;
                if (!is(path, leaf) or options.follow_symlinks or !inside(dir, path, expected))
                    return error.AccessDenied;
                held_opens += 1;
            }
            return std.testing.io.vtable.dirOpenFile(userdata, dir, path, options);
        }
        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (deny(dir, path)) {
                opens += 1;
                return error.AccessDenied;
            }
            return std.testing.io.vtable.dirOpenDir(userdata, dir, path, options);
        }
    };
    Probe.project = project_scope;
    Probe.package_root = shared;
    Probe.skills_dir = try Fixture.identity(tmp.dir, plain, a, "bound-shared/skills");
    Probe.prompts_dir = try Fixture.identity(tmp.dir, plain, a, "bound-shared/prompts");
    Probe.phase = .baseline;
    Probe.stats = 0;
    Probe.opens = 0;
    Probe.held_opens = 0;
    defer {
        Probe.project = "";
        Probe.package_root = "";
        Probe.skills_dir = "";
        Probe.prompts_dir = "";
        Probe.phase = .baseline;
    }
    var table = plain.vtable.*;
    table.dirStatFile = Probe.stat;
    table.dirOpenFile = Probe.open;
    table.dirOpenDir = Probe.openDir;
    const io: Io = .{ .userdata = plain.userdata, .vtable = &table };
    const initial = try Fixture.config(a, &.{
        .{ .source = label, .skills = &.{"skills/policy-first-skill.md"}, .prompts = &.{ "prompts/policy-picked.md", "prompts/policy-registry-denied.md", "prompts/policy-undeclared.md" } },
        .{ .source = other_label, .prompts = &.{"prompts/never-load.md"} },
        .{ .source = personal_label, .prompts = &.{} },
    });
    try tmp.dir.writeFile(plain, .{ .sub_path = settings_path, .data = initial });
    var base = try resource_mod.Snapshot.load(t.allocator, io, cwd, profile, Fixture.options(trust_only));
    defer base.deinit();
    try t.expectEqual(@as(usize, 6), base.commands.len);
    try t.expect(Fixture.command(base, "skill:policy-other-skill") != null and Fixture.command(base, "policy-replacement") != null);
    try Fixture.twins(base);

    Probe.phase = .no_trust;
    var user = try resource_mod.Snapshot.load(t.allocator, io, cwd, profile, Fixture.options(untrusted));
    defer user.deinit();
    try t.expect(Fixture.command(user, "project-twin") == null and Fixture.command(user, "personal-twin") != null);
    const personal = Fixture.command(user, "policy-registry-denied") orelse return error.MissingPersonalResource;
    try t.expectEqualStrings("user", personal.sourceInfo.scope);

    Probe.phase = .first;
    var snap = try resource_mod.Snapshot.load(t.allocator, io, cwd, profile, Fixture.options(opted));
    defer snap.deinit();
    try t.expectEqual(@as(usize, 2), Probe.held_opens);
    try t.expectEqual(@as(usize, 4), snap.commands.len);
    try Fixture.twins(snap);
    const picked = Fixture.command(snap, "policy-picked") orelse return error.MissingSelectedProjectPrompt;
    try t.expectEqualStrings("project", picked.sourceInfo.scope);
    try t.expectEqualStrings("package", picked.sourceInfo.origin);
    try t.expectEqualStrings("selected fictional prompt", picked.description);
    try t.expectEqualStrings("First fictional prompt one.", (try snap.expand(a, "/policy-picked one", "model", "offline")).?);

    Probe.phase = .baseline;
    var explicit_order = Fixture.options(opted);
    explicit_order.template_args = &.{"policy-picked.md"};
    var with_explicit = try resource_mod.Snapshot.load(t.allocator, io, cwd, profile, explicit_order);
    defer with_explicit.deinit();
    const winner = Fixture.command(with_explicit, "policy-picked") orelse return error.MissingExplicitWinner;
    try t.expectEqualStrings("temporary", winner.sourceInfo.scope);
    try t.expectEqualStrings("Explicit fictional override.", (try with_explicit.expand(a, "/policy-picked", "model", "offline")).?);

    var sess = try session_mod.Session.init(t.allocator, "project-member-fixture", cwd);
    defer sess.deinit();
    var model: ?[]const u8 = null;
    var provider: ?[]const u8 = null;
    var model_owned = false;
    var system: ?[]u8 = try snap.systemPrompt(t.allocator, null);
    defer if (system) |bytes| t.allocator.free(bytes);
    var context: ?[]u8 = null;
    defer if (context) |bytes| t.allocator.free(bytes);
    var cfg = @import("../agent/loop.zig").AgentConfig{ .system_prompt = system.?, .context_prompt = snap.context_prompt };
    var live: live_state.LiveState = .{
        .gpa = t.allocator,
        .io = io,
        .cwd = cwd,
        .agent_dir = profile,
        .snapshot = &snap,
        .agent_cfg = &cfg,
        .owned_system = &system,
        .owned_context = &context,
        .model_display = &model,
        .model_display_owned = &model_owned,
        .trust_project = true,
    };
    const slash: SlashContext = .{
        .gpa = t.allocator,
        .io = io,
        .cwd = cwd,
        .sess = &sess,
        .session_dir = null,
        .agent_dir = profile,
        .model = &model,
        .provider = &provider,
        .settings_text = "",
        .trust_project = true,
        .live = &live,
    };
    try t.expect(std.mem.indexOf(u8, cfg.system_prompt, "<name>policy-first-skill</name>") != null);
    try t.expect(std.mem.indexOf(u8, cfg.system_prompt, "<name>policy-other-skill</name>") == null);

    Probe.phase = .missing;
    const default_skills = try Fixture.config(a, &.{.{ .source = label, .prompts = &.{"prompts/policy-replacement.md"} }});
    try tmp.dir.writeFile(plain, .{ .sub_path = settings_path, .data = default_skills });
    try t.expectEqual(.handled, try handle(slash, "/reload"));
    try t.expect(Fixture.command(snap, "skill:policy-first-skill") != null and Fixture.command(snap, "skill:policy-other-skill") != null);
    const changed = Fixture.command(snap, "policy-replacement") orelse return error.MissingReloadedProjectPrompt;
    try t.expectEqualStrings("project", changed.sourceInfo.scope);
    try t.expectEqualStrings("replacement fictional prompt", changed.description);
    try t.expectEqualStrings("Second fictional prompt two.", (try snap.expand(a, "/policy-replacement two", "model", "offline")).?);
    try t.expect(Fixture.command(snap, "policy-picked") == null);

    Probe.phase = .replacement;
    const prompts_only = try Fixture.config(a, &.{.{ .source = label, .skills = &.{}, .prompts = &.{"prompts/policy-replacement.md"} }});
    try tmp.dir.writeFile(plain, .{ .sub_path = settings_path, .data = prompts_only });
    try t.expectEqual(.handled, try handle(slash, "/reload"));
    try t.expectEqual(@as(usize, 3), snap.commands.len);
    try t.expect(std.mem.indexOf(u8, cfg.system_prompt, "policy-first-skill") == null);
    const last_good = snap.commands.ptr;
    const last_system = try a.dupe(u8, cfg.system_prompt);

    Probe.phase = .invalid;
    const BadProjectRow = struct { source: []const u8, autoload: bool = false, skills: []const []const u8 = &.{} };
    const bad = try std.json.Stringify.valueAlloc(a, .{ .packages = [_]BadProjectRow{.{ .source = label }} }, .{});
    try tmp.dir.writeFile(plain, .{ .sub_path = settings_path, .data = bad });
    try t.expectError(error.UnsupportedProjectPackageMemberField, handle(slash, "/reload"));
    try tmp.dir.writeFile(plain, .{ .sub_path = settings_path, .data = prompts_only });
    try tmp.dir.writeFile(plain, .{ .sub_path = manifest_path, .data = "{\"name\":\"changed-fixture\",\"pi\":{\"prompts\":[\"prompts/policy-replacement.md\"]}}" });
    try t.expectError(error.PackageNameChanged, handle(slash, "/reload"));
    try t.expect(snap.commands.ptr == last_good);
    try t.expectEqualStrings(last_system, cfg.system_prompt);
    try t.expectEqualStrings("Second fictional prompt still.", (try snap.expand(a, "/policy-replacement still", "model", "offline")).?);

    // Both empty lists keep the whole project row as a shadow, but never
    // reach the mismatched manifest or re-open the matching personal row.
    Probe.phase = .empty;
    const neither = try Fixture.config(a, &.{.{ .source = label, .skills = &.{}, .prompts = &.{} }});
    try tmp.dir.writeFile(plain, .{ .sub_path = settings_path, .data = neither });
    try t.expectEqual(.handled, try handle(slash, "/reload"));
    try t.expectEqual(@as(usize, 2), snap.commands.len);
    try Fixture.twins(snap);
    var flags = Fixture.options(opted);
    flags.no_skills = true;
    flags.no_prompt_templates = true;
    flags.template_args = &.{"policy-picked.md"};
    var explicit = try resource_mod.Snapshot.load(t.allocator, io, cwd, profile, flags);
    defer explicit.deinit();
    try t.expectEqual(@as(usize, 1), explicit.commands.len);
    try t.expectEqualStrings("temporary", explicit.commands[0].sourceInfo.scope);
    try t.expectEqualStrings("Explicit fictional override.", (try explicit.expand(a, "/policy-picked", "model", "offline")).?);
    try t.expectEqual(@as(usize, 0), Probe.stats);
    try t.expectEqual(@as(usize, 0), Probe.opens);
    try t.expectEqualStrings(user_registry, try tmp.dir.readFileAlloc(plain, "profile/packages.json", a, .limited(16 * 1024)));
    try t.expectEqualStrings(project_registry, try tmp.dir.readFileAlloc(plain, "work/.pi/packages.json", a, .limited(16 * 1024)));
}
