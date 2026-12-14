//! Fullscreen-only selection. Never reparse a model ID, path or archived
//! user turn as a command. Plain and redirected modes keep command semantics.
const std = @import("std");
const Io = std.Io;
const editor = @import("../tui/editor.zig");
const picker = @import("../tui/picker.zig");
const ModelItem = @import("../tui/model_search.zig").Item;
const selectorLabel = @import("model_listing.zig").selectorLabel;
const render = @import("../tui/render.zig");
const session = @import("../agent/session.zig");
const slash = @import("slash.zig");
const live_state = @import("live_state.zig");

pub const Result = union(enum) {
    skip,
    handled,
    // On fork, the caller takes ownership of a literal prompt for review.
    switched: ?[]u8,
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn preview(text: []const u8) []const u8 {
    if (text.len <= 256) return text;
    var i: usize = 256;
    while (i > 0 and text[i] & 0xc0 == 0x80) i -= 1;
    return text[0..i];
}

/// Both startup and slash commands select by position in the original
/// snapshot. An imported ID or display name need not be unique.
pub fn savedSession(gpa: std.mem.Allocator, io: Io, reader: *Io.Reader, rows: []const session.SessionInfo) !?usize {
    if (rows.len > 20000) return error.TooManyEntriesForPicker;
    var memory = std.heap.ArenaAllocator.init(gpa);
    defer memory.deinit();
    const a = memory.allocator();
    const labels = try a.alloc([]const u8, rows.len);
    const saved = try a.alloc(picker.Saved, rows.len);
    for (rows, 0..) |row, i| {
        saved[i] = .{ .named = std.mem.trim(u8, row.name, " \t\r\n").len != 0, .path = row.path };
        labels[i] = try std.fmt.allocPrint(a, "{s}  {s}{s}{s}  {s}", .{
            preview(row.name),           preview(row.id),                         if (row.first_message != null) "  " else "",
            row.first_message orelse "", preview(std.fs.path.basename(row.path)),
        });
    }
    return picker.selectMenu(gpa, io, reader, "Resume a saved session", labels, 0, .{ .saved = saved });
}

pub fn dispatch(ctx: slash.SlashContext, reader: *Io.Reader, command: []const u8) !Result {
    const fork = eq(command, "/fork");
    const tree = eq(command, "/tree");
    const resuming = eq(command, "/resume");
    var scratch = std.heap.ArenaAllocator.init(ctx.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var menu = command;

    if (eq(menu, "/settings")) {
        const live = ctx.live orelse return .skip;
        const cfg = live.agent_cfg;
        const theme = if (ctx.themes) |t| t.registry.get().name else "(none)";
        const labels = [_][]const u8{
            "Show current and startup settings",
            try std.fmt.allocPrint(a, "Model: {s}", .{cfg.model orelse "(default)"}),
            try std.fmt.allocPrint(a, "Cycling scope: {d} models", .{live.choices.len}),
            try std.fmt.allocPrint(a, "Thinking guidance: {s}", .{live.thinking orelse "off"}),
            try std.fmt.allocPrint(a, "Theme: {s}", .{theme}),
            if (cfg.stream) "Streaming: on" else "Streaming: off",
            if (cfg.verbose) "Tool output: expanded" else "Tool output: collapsed",
        };
        const which = try picker.select(ctx.gpa, ctx.io, reader, "Runtime settings (this process only)", &labels, 0) orelse return .handled;
        switch (which) {
            0 => return .skip, // Print the normal /settings report.
            1 => menu = "/model",
            2 => menu = "/scoped-models",
            3 => menu = "/thinking",
            4 => menu = "/theme",
            5 => {
                const selected = try picker.select(ctx.gpa, ctx.io, reader, "Stream future responses", &.{ "Off", "On" }, @intFromBool(cfg.stream)) orelse return .handled;
                cfg.stream = selected == 1;
                try render.printLine(ctx.io, if (cfg.stream) "Streaming: on" else "Streaming: off");
                return .handled;
            },
            6 => {
                const selected = try picker.select(ctx.gpa, ctx.io, reader, "Tool output for future turns", &.{ "Collapsed", "Expanded" }, @intFromBool(cfg.verbose)) orelse return .handled;
                _ = try slash.handle(ctx, if (selected == 1) "/tool-output on" else "/tool-output off");
                return .handled;
            },
            else => unreachable,
        }
    }

    if (eq(menu, "/thinking")) {
        const live = ctx.live orelse return .skip;
        const levels = &@import("resources.zig").thinking_levels;
        var current: usize = 0;
        for (levels, 0..) |level, i| if (eq(level, live.thinking orelse "off")) {
            current = i;
            break;
        };
        const selected = try picker.select(ctx.gpa, ctx.io, reader, "Thinking level (prompt guidance)", levels, current) orelse return .handled;
        try live_state.applyThinking(live, levels[selected]);
        _ = try slash.handle(ctx, "/thinking");
        return .handled;
    }

    if (eq(menu, "/theme")) {
        const themes = &(ctx.themes orelse return .skip).registry;
        const labels = try a.alloc([]const u8, themes.items.items.len);
        for (themes.items.items, labels) |item, *label| label.* = item.name;
        const selected = try picker.select(ctx.gpa, ctx.io, reader, "Select theme", labels, themes.active) orelse return .handled;
        try themes.select(labels[selected]);
        render.setPalette(themes.get());
        try render.printLine(ctx.io, try std.fmt.allocPrint(a, "Theme: {s}", .{themes.get().name}));
        return .handled;
    }

    if (eq(menu, "/scoped-models")) {
        const live = ctx.live orelse return .skip;
        const labels = try a.alloc([]const u8, live.available.len);
        const enabled = try a.alloc(bool, live.available.len);
        const order = try live_state.scopeOrder(live, a);
        const before_order = try a.dupe(usize, order);
        @memset(enabled, false);
        for (order[0..live.choices.len]) |row| enabled[row] = true;
        const items = try a.alloc(ModelItem, live.available.len);
        for (live.available, labels, items) |m, *label, *item| {
            item.* = m.searchItem();
            label.* = try selectorLabel(a, item.*, false);
        }
        const before = try a.dupe(bool, enabled);
        _ = try picker.selectMenu(ctx.gpa, ctx.io, reader, "Select models for cycling", labels, 0, .{
            .models = .{ .enabled = enabled, .order = order, .items = items },
        }) orelse return .handled;
        if (std.mem.indexOfScalar(bool, enabled, true) == null) {
            try render.printLine(ctx.io, "Keep at least one model. Scope unchanged.");
        } else {
            if (!std.mem.eql(bool, before, enabled) or !std.mem.eql(usize, before_order, order))
                try live_state.chooseOrderedScope(live, enabled, order);
            try render.printLine(ctx.io, try std.fmt.allocPrint(a, "Cycling scope: {d} models", .{live.choices.len}));
        }
        return .handled;
    }
    if (!fork and !tree and !eq(menu, "/model") and !resuming) return .skip;

    if (eq(menu, "/model")) {
        const live = ctx.live orelse return .skip;
        const labels = try a.alloc([]const u8, live.available.len);
        const items = try a.alloc(ModelItem, live.available.len);
        var selected: usize = 0;
        for (live.available, 0..) |m, i| {
            const current = eq(ctx.model.* orelse "", m.id);
            if (current) selected = i;
            items[i] = m.searchItem();
            labels[i] = try selectorLabel(a, items[i], current);
        }
        const choice = try picker.selectMenu(ctx.gpa, ctx.io, reader, "Select model", labels, selected, .{ .model_select = items }) orelse return .handled;
        const id = live.available[choice].id;
        try live_state.applyModel(live, id);
        try render.printLine(ctx.io, try std.fmt.allocPrint(a, "Model: {s}", .{id}));
        return .handled;
    }

    const store = ctx.store orelse return .skip;
    if (resuming) {
        // Header IDs need not be unique. Use the exact selected file rather
        // than an ID prefix resolved again against the live directory.
        const rows = try session.listSessionsForCwd(ctx.gpa, ctx.io, store.dir, ctx.cwd);
        defer session.freeSessions(ctx.gpa, rows);
        const choice = try savedSession(ctx.gpa, ctx.io, reader, rows) orelse return .handled;
        try store.resumeListed(ctx.io, rows[choice].path, ctx.cwd);
        try render.printLine(ctx.io, "Session resumed.");
        return .{ .switched = null };
    }

    const entries = ctx.sess.entries.items;
    if (entries.len > 20000) return error.TooManyEntriesForPicker;
    if (tree) {
        const view = try @import("tree.zig").outline(a, ctx.sess);
        const nodes = try a.alloc(picker.Node, entries.len);
        const labels = try a.alloc([]const u8, entries.len);
        for (view.rows, nodes, labels, 0..) |row, *node, *label, i| {
            const e = entries[row.index];
            const active_tip = if (ctx.sess.lastEntryId()) |tip| eq(tip, e.id) else false;
            const assistant_failed = if (e.stopReason()) |reason| reason != .stop and reason != .toolUse else false;
            node.* = .{
                .parent = row.parent,
                .end = row.end,
                .user_turn = e.kind != .summary and eq(e.role, "user"),
                .tool_result = eq(e.role, "tool"),
                .labeled = e.label != null,
                .bookkeeping = e.hiddenCustom() or (e.kind == .message and e.context_reset),
                .empty_assistant = !active_tip and eq(e.role, "assistant") and !assistant_failed and std.mem.trim(u8, e.content, " \t\r\n").len == 0,
            };
            const gutter = "| " ** 6;
            const indent = gutter[0 .. @min(row.indent, 6) * 2];
            const text = if (e.hiddenCustom()) "[hidden custom message]" else if (editor.validDraft(preview(e.content))) preview(e.content) else "[unavailable]";
            label.* = try std.fmt.allocPrint(a, "{s}{s}{s}{s} {s} {s}  {s}", .{
                if (i == view.selected) "* " else if (row.on_path) ". " else "  ",
                indent,
                if (row.indent > 6) "+ " else "",
                preview(e.id),
                preview(e.role),
                preview(e.label orelse ""),
                text,
            });
        }
        const configured = if (ctx.presentation) |presentation|
            presentation.tree_filter
        else if (ctx.live) |live|
            if (live.settings) |settings| settings.tree_filter else null
        else
            null;
        const layout: picker.Layout = if (configured) |mode| .{ .tree_with_filter = .{ .nodes = nodes, .initial = mode } } else .{ .tree = nodes };
        const chosen = try picker.selectMenu(ctx.gpa, ctx.io, reader, "Select branch tip", labels, view.selected, layout) orelse return .handled;
        try store.selectLeaf(ctx.io, entries[view.rows[chosen].index].id);
        try render.printLine(ctx.io, "Branch selected.");
        return .{ .switched = null };
    }

    var labels: std.ArrayList([]const u8) = .empty;
    var indices: std.ArrayList(usize) = .empty;
    const active = ctx.sess.lastEntryId() orelse "";
    var remaining = entries.len;
    while (remaining > 0) {
        remaining -= 1;
        const e = entries[remaining];
        if (e.kind == .summary or !eq(e.role, "user")) continue;
        const text = if (editor.validDraft(preview(e.content))) preview(e.content) else "[unavailable]";
        try labels.append(a, try std.fmt.allocPrint(a, "{s}{s} {s} {s}  {s}", .{
            if (eq(e.id, active)) "* " else "  ", preview(e.id), preview(e.role), preview(e.label orelse ""), text,
        }));
        try indices.append(a, remaining);
    }
    const chosen = try picker.select(ctx.gpa, ctx.io, reader, "Fork before a user turn and edit its text", labels.items, 0) orelse return .handled;
    const entry = entries[indices.items[chosen]];
    if (!editor.validDraft(entry.content)) return error.InvalidDraft;
    const text = try ctx.gpa.dupe(u8, entry.content);
    errdefer ctx.gpa.free(text);
    try store.switchTo(ctx.io, .{ .branch = entry.parent_id });
    try render.printLine(ctx.io, "Forked. Edit the literal draft; Enter sends, Ctrl+C discards.");
    return .{ .switched = text };
}
