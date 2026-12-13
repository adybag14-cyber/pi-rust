//! Fullscreen-only selection. Never reparse a model ID, path or archived
//! user turn as a command. Plain and redirected modes keep command semantics.
const std = @import("std");
const Io = std.Io;
const editor = @import("../tui/editor.zig");
const picker = @import("../tui/picker.zig");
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
    for (rows, 0..) |row, i| {
        labels[i] = try std.fmt.allocPrint(a, "{s}  {s}  {s}", .{ preview(row.name), preview(row.id), preview(std.fs.path.basename(row.path)) });
    }
    return picker.select(gpa, io, reader, "Resume a saved session", labels, 0);
}

pub fn dispatch(ctx: slash.SlashContext, reader: *Io.Reader, command: []const u8) !Result {
    const fork = eq(command, "/fork");
    const tree = eq(command, "/tree");
    const model = eq(command, "/model");
    const resuming = eq(command, "/resume");
    if (!fork and !tree and !model and !resuming) return .skip;
    var scratch = std.heap.ArenaAllocator.init(ctx.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();

    if (model) {
        const live = ctx.live orelse return .skip;
        const labels = try a.alloc([]const u8, live.available.len);
        var selected: usize = 0;
        for (live.available, 0..) |m, i| {
            const current = eq(ctx.model.* orelse "", m.id);
            if (current) selected = i;
            labels[i] = try std.fmt.allocPrint(a, "{s}{s}  {s}", .{ if (current) "* " else "  ", m.id, m.name });
        }
        const choice = try picker.select(ctx.gpa, ctx.io, reader, "Select model", labels, selected) orelse return .handled;
        const id = live.available[choice].id;
        try live_state.applyModel(live, id);
        try render.printLine(ctx.io, try std.fmt.allocPrint(a, "Model: {s}", .{id}));
        return .handled;
    }

    const store = ctx.store orelse return .skip;
    if (resuming) {
        // Header IDs need not be unique. Use the exact selected file rather
        // than an ID prefix resolved again against the live directory.
        const rows = try session.listSessions(ctx.gpa, ctx.io, store.dir);
        defer session.freeSessions(ctx.gpa, rows);
        const choice = try savedSession(ctx.gpa, ctx.io, reader, rows) orelse return .handled;
        try store.resumeSession(ctx.io, rows[choice].path);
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
            node.* = .{ .parent = row.parent, .end = row.end };
            const gutter = "| " ** 6;
            const indent = gutter[0 .. @min(row.indent, 6) * 2];
            const text = if (editor.validDraft(preview(e.content))) preview(e.content) else "[unavailable]";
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
        const chosen = try picker.selectMenu(ctx.gpa, ctx.io, reader, "Select branch tip", labels, view.selected, nodes) orelse return .handled;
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
