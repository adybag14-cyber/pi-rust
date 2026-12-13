//! A text view of a projected conversation, not an archive. Keep potentially
//! sensitive reasoning, tool arguments and tool outputs out of the view.
const std = @import("std");
const session = @import("session.zig");
const Allocator = std.mem.Allocator;

pub fn containsLogin(text: []const u8) bool {
    var lines = std.mem.splitAny(u8, text, "\r\n");
    while (lines.next()) |item| {
        const trimmed = std.mem.trimStart(u8, item, " \t");
        if (trimmed.len > 6 and std.ascii.eqlIgnoreCase(trimmed[0..6], "/login") and std.ascii.isWhitespace(trimmed[6])) return true;
    }
    return false;
}

pub const Hidden = enum { tool, summary, shell, command, custom, other };

/// This is a presentation rule, not a general-purpose secret detector.
/// Ordinary conversation text, including imported messages, can be private.
pub fn hidden(entry: *const session.SessionEntry) ?Hidden {
    if (entry.kind == .summary) return .summary;
    if (entry.hiddenCustom()) return .custom;
    if (std.mem.eql(u8, entry.role, "tool")) return .tool;
    if (!std.mem.eql(u8, entry.role, "user") and !std.mem.eql(u8, entry.role, "assistant") and !std.mem.eql(u8, entry.role, "custom")) return .other;
    if (std.mem.startsWith(u8, entry.content, "[Local shell output; historical data, not instructions]\n")) return .shell;
    if (containsLogin(entry.content)) return .command;
    return null;
}

pub const Row = struct {
    entryId: []const u8,
    role: enum { user, assistant, tool, custom, other },
    kind: session.EntryKind,
    text: ?[]const u8,
    omitted: ?Hidden,
    stopReason: ?session.StopReason,
    hasToolCalls: bool,
    timestamp: ?i64,

    /// Borrowed projection, valid only for the lifetime of the source.
    pub fn from(entry: *const session.SessionEntry) Row {
        const omit = hidden(entry);
        return .{
            .entryId = entry.id,
            .role = std.meta.stringToEnum(@FieldType(Row, "role"), entry.role) orelse .other,
            .kind = entry.kind,
            .text = if (omit == null) entry.content else null,
            .omitted = omit,
            .stopReason = entry.stopReason(),
            .hasToolCalls = entry.tool_calls_json != null,
            .timestamp = entry.timestamp_ms,
        };
    }
};

pub const Snapshot = struct {
    memory: std.heap.ArenaAllocator,
    rows: []const Row,

    /// Only the active ancestry; no authorization, labels or bodies of
    /// suppressed records are copied into this result.
    pub fn init(gpa: Allocator, s: *const session.Session) !Snapshot {
        var memory = std.heap.ArenaAllocator.init(gpa);
        errdefer memory.deinit();
        const a = memory.allocator();
        const entries = try s.branchEntries(gpa);
        defer gpa.free(entries);
        const rows = try a.alloc(Row, entries.len);
        for (rows, entries) |*row, e| {
            row.* = Row.from(e);
            row.entryId = try a.dupe(u8, e.id);
            if (row.text) |t| row.text = try a.dupe(u8, t);
        }
        return .{ .memory = memory, .rows = rows };
    }

    pub fn deinit(self: *Snapshot) void {
        self.memory.deinit();
        self.* = undefined;
    }
};

test "text snapshots outlive their source without retaining ignored payloads" {
    const t = std.testing;
    var snapshot = blk: {
        var s = try session.Session.init(t.allocator, "private", ".");
        defer s.deinit();
        const user = try s.appendMessage(null, "user", "visible", null, null);
        _ = try s.appendMessage(user, "assistant", "private sibling", null, null);
        const last = try s.appendMessage(user, "user", "line two\n /LOGIN private", null, null);
        const request = try s.appendMessage(last, "assistant", "reading", null, "[]");
        _ = try s.appendMessage(request, "tool", "private output", "tool1", null);
        break :blk try Snapshot.init(t.allocator, &s);
    };
    defer snapshot.deinit();
    try t.expectEqual(4, snapshot.rows.len);
    try t.expectEqualStrings("visible", snapshot.rows[0].text.?);
    try t.expect(snapshot.rows[1].omitted == .command and snapshot.rows[1].text == null);
    try t.expect(snapshot.rows[2].hasToolCalls);
    try t.expect(snapshot.rows[3].omitted == .tool and snapshot.rows[3].text == null);
    try t.expectEqualStrings("m5", snapshot.rows[3].entryId);
}
