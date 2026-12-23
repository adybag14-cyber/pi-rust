//! A text view of a projected conversation, not an archive. Keep potentially
//! sensitive reasoning, tool arguments and tool outputs out of the view.
const std = @import("std");
const session = @import("session.zig");
const Allocator = std.mem.Allocator;

/// Be at least as conservative as the template grammar. This only
/// prevents a local command from being shown or passed to a provider;
/// accepting an actual login stays a separate, stricter local action.
pub fn containsLogin(text: []const u8) bool {
    const width = @import("command_space.zig").width;
    if (std.mem.indexOfScalar(u8, text, '/') == null) return false;
    var at_start = true;
    var pos: usize = 0;
    while (pos < text.len) {
        const rest = text[pos..];
        const n = width(rest);
        if (n == 0) {
            if (at_start and rest.len > 6 and std.ascii.eqlIgnoreCase(rest[0..6], "/login") and width(rest[6..]) != 0) return true;
            at_start = false;
            pos += 1;
        } else {
            if (rest[0] == '\n' or rest[0] == '\r' or
                (n == 3 and rest[1] == 0x80 and (rest[2] == 0xa8 or rest[2] == 0xa9))) at_start = true;
            pos += n;
        }
    }
    return false;
}

test "template separators cannot turn a local login into provider text" {
    for ([_][]const u8{
        "/login\u{a0}dummy",
        "\u{feff}\u{3000}/LOGIN\u{2002}dummy",
        "intro\u{2028}/login dummy",
        "intro\u{2029}\t/login\u{205f}dummy",
        "intro\r\n /login\tdummy",
    }) |text| try std.testing.expect(containsLogin(text));
    for ([_][]const u8{ "", "/login", "/logins page", "explain /login options", "dir/login info" }) |text|
        try std.testing.expect(!containsLogin(text));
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

/// Only a completed visible answer carries text, borrowed from the
/// selected stored ancestry until the next session mutation.
pub const CurrentTurnAssistantText = union(enum) {
    complete: []const u8,
    incomplete,
    terminalDiagnostic,
    toolOnly,
    noVisibleText,
};

const current_assistant_max_rows: usize = 4096;
const current_assistant_max_bytes: usize = 256 * 1024;

/// The most recent assistant/tool outcome must belong to an actual user
/// turn on this selected ancestry. Do not cross ambiguous or replayed
/// boundaries, and only inspect text once the relevant row is known.
pub fn currentTurnAssistantText(sess: *const session.Session) !CurrentTurnAssistantText {
    return currentTurnAssistantTextImpl(sess, false);
}

pub fn currentTurnAssistantRpcText(sess: *const session.Session) !CurrentTurnAssistantText {
    return currentTurnAssistantTextImpl(sess, true);
}

fn currentTurnAssistantTextImpl(sess: *const session.Session, comptime rpc: bool) !CurrentTurnAssistantText {
    var current = sess.lastEntryId();
    var latest: ?*const session.SessionEntry = null;
    var scanned: usize = 0;
    while (current) |id| {
        if (scanned >= sess.entries.items.len) return error.InvalidSession;
        if (scanned == current_assistant_max_rows) return error.AssistantTurnTooDeep;
        scanned += 1;
        const row = sess.entry(id) orelse return error.InvalidSession;
        current = row.parent_id;
        if (row.kind != .message) return .incomplete;

        if (std.mem.eql(u8, row.role, "user")) {
            const selected = latest orelse return .incomplete;
            if (row.is_error or row.tool_call_id != null or row.tool_name != null or row.tool_calls_json != null) return .incomplete;
            if (row.content.len > current_assistant_max_bytes) return error.AssistantTurnTooLarge;
            if (hidden(row) != null) return .incomplete;

            const reason = selected.stopReason() orelse return .toolOnly;
            if (selected.is_error or reason.failure()) return .terminalDiagnostic;
            if (reason == .toolUse) return .toolOnly;
            if (reason != .stop or selected.tool_call_id != null or selected.tool_name != null) return .incomplete;
            if (selected.content.len > current_assistant_max_bytes) return error.AssistantTurnTooLarge;
            if (hidden(selected) != null) return .noVisibleText;
            const raw = if (rpc) selected.projected_assistant_rpc_text orelse selected.content else selected.content;
            if (rpc and selected.projected_assistant_rpc_text != null) {
                // Removing a display marker can join formerly separated words.
                // Apply the same exclusion to that view without broadening it.
                var projected = selected.*;
                projected.content = raw;
                if (hidden(&projected) != null) return .noVisibleText;
            }
            const answer_text = @import("command_space.zig").trim(raw);
            if (answer_text.len == 0) return .noVisibleText;
            return .{ .complete = answer_text };
        }

        if (std.mem.eql(u8, row.role, "assistant") or std.mem.eql(u8, row.role, "tool")) {
            if (latest == null) latest = row;
        } else if (!std.mem.eql(u8, row.role, "custom") and !std.mem.eql(u8, row.role, "system")) return .incomplete;
    }
    return .incomplete;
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
        return initProjection(gpa, s, false);
    }

    fn initProjection(gpa: Allocator, s: *const session.Session, comptime check_authored: bool) !Snapshot {
        const count = try s.branchEntryCountAt(null);
        var memory = std.heap.ArenaAllocator.init(gpa);
        errdefer memory.deinit();
        const a = memory.allocator();
        const rows = try a.alloc(Row, count);
        var current = s.lastEntryId();
        var pos = rows.len;
        // Walk the validated ancestry into its final oldest-to-newest slots.
        while (current) |id| {
            if (pos == 0) return error.InvalidSession;
            const e = s.entry(id) orelse return error.InvalidSession;
            pos -= 1;
            const row = &rows[pos];
            row.* = Row.from(e);
            if (check_authored and row.omitted == null) {
                if (archiveOmission(e, row.role)) |omit| {
                    row.omitted = omit;
                    row.text = null;
                }
            }
            row.entryId = try a.dupe(u8, e.id);
            if (row.text) |t| row.text = try a.dupe(u8, t);
            current = e.parent_id;
        }
        if (pos != 0) return error.InvalidSession;
        return .{ .memory = memory, .rows = rows };
    }

    pub fn deinit(self: *Snapshot) void {
        self.memory.deinit();
        self.* = undefined;
    }
};

fn archiveOmission(entry: *const session.SessionEntry, role: @FieldType(Row, "role")) ?Hidden {
    if (role != .user and role != .assistant) return null;
    const authored = entry.projected_assistant_rpc_text orelse return null;
    if (authored.len > entry.content.len) return null;
    var candidate = entry.*;
    candidate.content = authored;
    return hidden(&candidate);
}

/// Detached SDK projection only; the default snapshot keeps its display rules.
pub fn snapshotArchive(gpa: Allocator, s: *const session.Session) !Snapshot {
    return Snapshot.initProjection(gpa, s, true);
}

test "text snapshots fit final owned storage without a temporary ancestry vector" {
    const t = std.testing;
    const Reference = struct {
        fn measure(backing: *std.heap.FixedBufferAllocator) !usize {
            var memory = std.heap.ArenaAllocator.init(backing.allocator());
            defer memory.deinit();
            const a = memory.allocator();
            _ = try a.alloc(Row, 3);
            const first_extent = backing.end_index;
            // Same sizes in either direction: visible, omitted, visible.
            for ([_]bool{ true, false, true }) |visible| {
                _ = try a.dupe(u8, "m0");
                if (visible) _ = try a.dupe(u8, "x");
            }
            try t.expectEqual(first_extent, backing.end_index);
            return backing.end_index;
        }
    };

    var storage: [2048]u8 align(64) = undefined;
    var result_backing: std.heap.FixedBufferAllocator = undefined;
    var snapshot = blk: {
        var source = try session.Session.init(t.allocator, "bounded-snapshot", ".");
        defer source.deinit();
        const root = try source.appendMessage(null, "user", "a", null, null);
        _ = try source.appendMessage(root, "assistant", "off branch", null, null);
        const middle = try source.append(.{
            .id = "",
            .parent_id = root,
            .role = "custom",
            .custom_type = "fixture",
            .display = false,
            .content = "omitted",
        });
        const tip = try source.appendMessage(middle, "assistant", "b", null, null);

        var calibration = std.heap.FixedBufferAllocator.init(&storage);
        const limit = try Reference.measure(&calibration);
        {
            var crowded = std.heap.FixedBufferAllocator.init(storage[0..limit]);
            const caller = crowded.allocator();
            const old_ancestry = try source.branchEntries(caller);
            defer caller.free(old_ancestry);
            try t.expectEqual(@as(usize, 3), old_ancestry.len);
            try t.expect(crowded.end_index > 0);
            try t.expectError(error.OutOfMemory, Reference.measure(&crowded));
        }

        result_backing = std.heap.FixedBufferAllocator.init(storage[0..limit]);
        var result = try Snapshot.init(result_backing.allocator(), &source);
        errdefer result.deinit();
        try t.expectEqual(limit, result_backing.end_index);
        for (result.rows, [_][]const u8{ root, middle, tip }) |row, id| {
            const original = source.entry(id).?;
            try t.expect(row.entryId.ptr != original.id.ptr);
            if (row.text) |copied| try t.expect(copied.ptr != original.content.ptr);
        }
        break :blk result;
    };
    defer snapshot.deinit();
    try t.expectEqual(@as(usize, 3), snapshot.rows.len);
    try t.expectEqualStrings("m1", snapshot.rows[0].entryId);
    try t.expectEqualStrings("a", snapshot.rows[0].text.?);
    try t.expectEqualStrings("m3", snapshot.rows[1].entryId);
    try t.expect(snapshot.rows[1].role == .custom and snapshot.rows[1].omitted == .custom and snapshot.rows[1].text == null);
    try t.expectEqualStrings("m4", snapshot.rows[2].entryId);
    try t.expectEqualStrings("b", snapshot.rows[2].text.?);
}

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
