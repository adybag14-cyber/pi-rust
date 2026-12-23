//! Read-only projection of Pi v1/v2/v3 JSONL into a native Zig session.
//! The source may contain extension state, private reasoning, and alternate
//! branches. Import only the active, edited conversation, never the host state.
//! The surviving source IDs remain valid for labels and RPC cursors.
const std = @import("std");
const Session = @import("session.zig").Session;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

fn field(obj: Value, key: []const u8) !Value {
    if (obj != .object) return error.InvalidSession;
    return obj.object.get(key) orelse error.InvalidSession;
}

fn string(obj: Value, key: []const u8) ![]const u8 {
    const val = try field(obj, key);
    return if (val == .string) val.string else error.InvalidSession;
}

fn replacementContent(replacement: Value) !Value {
    const content = try field(replacement, "content");
    return if (content == .array or content == .string) content else error.InvalidSession;
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const Row = struct {
    data: Value,
    id: []const u8,
    kind: []const u8,
    parent: ?usize,

    fn stamp(self: Row) ?[24]u8 {
        const value = self.data.object.get("timestamp") orelse return null;
        return if (value == .string) @import("session.zig").isoTimestamp(value.string) else null;
    }
};

/// Staging allocations live only during import. Every saved field is copied.
pub fn project(gpa: Allocator, raw: []const u8) !Session {
    return projectAt(gpa, raw, null);
}

pub fn projectAt(gpa: Allocator, raw: []const u8, leaf: ?[]const u8) !Session {
    return convert(gpa, raw, leaf, false, null);
}

pub fn projectTree(gpa: Allocator, raw: []const u8) !Session {
    return convert(gpa, raw, null, true, null);
}

pub fn projectTreeForInspection(gpa: Allocator, raw: []const u8) !Session {
    return convertWithTreeUse(gpa, raw, null, true, null, .inspection);
}

// Internal caller: the Session bridge returns only an owned text snapshot.
pub fn projectAtForTranscriptInspection(gpa: Allocator, raw: []const u8, leaf: ?[]const u8) !Session {
    return convertWithTreeUse(gpa, raw, leaf, false, null, .inspection);
}

/// Source-to-message provenance for a single Pi context. Source ordinals
/// count records after the header, not physical lines. Entries do not retain
/// payloads, unprojected siblings, old replacements or hidden reasoning.
pub const Context = struct {
    memory: std.heap.ArenaAllocator,
    entries: []const Entry = &.{},
    selected_leaf: ?[]const u8 = null,
    /// Optional historical descriptors. These do not configure a provider.
    model: ?Model = null,
    thinking_level: []const u8 = "off",

    pub const Model = struct { provider: []const u8, model_id: []const u8 };

    pub const Entry = struct {
        id: []const u8,
        kind: []const u8,
        source_index: usize,
        edit_id: ?[]const u8,
        message_index: ?usize,
    };

    pub fn deinit(self: *Context) void {
        self.memory.deinit();
        self.* = undefined;
    }
};

const Edit = struct {
    id: []const u8,
    replacement: Value,
};

const Edits = std.StringHashMapUnmanaged(Edit);

fn removed(edits: *const Edits, id: []const u8) bool {
    return if (edits.get(id)) |edit| edit.replacement == .null else false;
}

/// Takes an uninitialized output. On success, deinit both the returned
/// session and the context; on failure no output needs to be freed.
pub fn explain(gpa: Allocator, raw: []const u8, leaf: ?[]const u8, context: *Context) !Session {
    if (raw.len > Session.max_session_bytes) return error.SessionTooLarge;
    context.* = .{ .memory = std.heap.ArenaAllocator.init(gpa) };
    errdefer context.deinit();
    return convert(gpa, raw, leaf, false, context);
}

fn descriptor(obj: Value, key: []const u8) ?[]const u8 {
    const value = string(obj, key) catch return null;
    return if (@import("session.zig").validLabel(value)) value else null;
}

fn modelDescriptor(obj: Value, key: []const u8) ?Context.Model {
    return .{
        .provider = descriptor(obj, "provider") orelse return null,
        .model_id = descriptor(obj, key) orelse return null,
    };
}

fn record(context: *Context, session: *const Session, branch: []const Row, start: usize, latest: ?usize, edits: *const Edits, index: *const std.StringHashMapUnmanaged(usize)) !void {
    const a = context.memory.allocator();
    if (branch.len != 0) context.selected_leaf = try a.dupe(u8, branch[branch.len - 1].id);
    // Settings follow the entire selected ancestry, including the portion
    // summarized by a later checkpoint. Copy only the final labels. Never
    // use archive metadata to select or authorize a model.
    var thinking: []const u8 = "off";
    var model: ?Context.Model = null;
    for (branch) |row| {
        if (eq(row.kind, "thinking_level_change")) {
            thinking = descriptor(row.data, "thinkingLevel") orelse "off";
        } else if (eq(row.kind, "model_change")) {
            model = modelDescriptor(row.data, "modelId");
        } else if (eq(row.kind, "message")) {
            const msg = row.data.object.get("message") orelse continue;
            if (eq(descriptor(msg, "role") orelse "", "assistant")) model = modelDescriptor(msg, "model");
        }
    }
    context.thinking_level = try a.dupe(u8, thinking);
    if (model) |m| context.model = .{ .provider = try a.dupe(u8, m.provider), .model_id = try a.dupe(u8, m.model_id) };
    const entries = try a.alloc(Context.Entry, branch.len - start);
    var next: usize = 0;
    var retained: usize = 0;
    for (0..entries.len) |i| {
        // The newest checkpoint moves to the front. Older checkpoints in
        // its retained range remain in the source view but emit no message.
        const pos = if (latest) |last| if (i == 0) last else if (start + i <= last) start + i - 1 else start + i else start + i;
        const row = branch[pos];
        if (latest) |last| {
            if (pos < last and eq(row.kind, "message") and eq(try string(try field(row.data, "message"), "role"), "system")) continue;
        }
        const entry = &entries[retained];
        retained += 1;
        const projected = next < session.entries.items.len and eq(session.entries.items[next].id, row.id);
        const editable = eq(row.kind, "message") or eq(row.kind, "custom_message") or eq(row.kind, "branch_summary") or eq(row.kind, "compaction");
        const edit = if (editable) edits.get(row.id) else null;
        entry.* = .{
            .id = try a.dupe(u8, row.id),
            .kind = if (eq(row.kind, "message")) "message" else try a.dupe(u8, row.kind),
            .source_index = index.get(row.id).?,
            .edit_id = if (edit) |e| try a.dupe(u8, e.id) else null,
            .message_index = if (projected) next else null,
        };
        if (projected) next += 1;
    }
    if (next != session.entries.items.len) return error.InvalidSession;
    context.entries = entries[0..retained];
}

const TreeUse = enum { ordinary, inspection };

fn convert(gpa: Allocator, raw: []const u8, leaf: ?[]const u8, tree: bool, context: ?*Context) !Session {
    return convertWithTreeUse(gpa, raw, leaf, tree, context, .ordinary);
}

fn convertWithTreeUse(gpa: Allocator, raw: []const u8, leaf: ?[]const u8, tree: bool, context: ?*Context, tree_use: TreeUse) !Session {
    var temp = std.heap.ArenaAllocator.init(gpa);
    defer temp.deinit();
    const arena = temp.allocator();
    var rows: std.ArrayList(Row) = .empty;
    var index: std.StringHashMapUnmanaged(usize) = .empty;
    var header: ?Value = null;
    var version: i64 = 1;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
        // Once full, the next nonblank row is outside the archive limit.
        if (header != null and rows.items.len >= 131072) return error.SessionTooLarge;
        try @import("../ai/wire.zig").checkJson(arena, line);
        const data = try std.json.parseFromSliceLeaky(Value, arena, line, .{});
        const kind = try string(data, "type");
        if (header == null) {
            if (!eq(kind, "session") or (try string(data, "id")).len == 0) return error.InvalidSession;
            // Legacy Pi v1 did not require a version field or per-entry IDs.
            if (data.object.get("version")) |v| {
                if (v != .integer or v.integer < 1 or v.integer > 3) return error.UnsupportedSessionVersion;
                version = v.integer;
            }
            header = data;
            continue;
        }
        if (eq(kind, "session")) return error.InvalidSession;
        // An edited or compacted tree may require multiple different
        // projections of the same ancestor. Never export a superseded prompt
        // or silently splice such branches into a single unedited tree.
        if (tree and (eq(kind, "context_edit") or eq(kind, "compaction") or eq(kind, "branch_summary")))
            return error.TreeRequiresProjection;
        // These deterministic v1 IDs exist only in this read-only projection.
        const id = if (version == 1) try std.fmt.allocPrint(arena, "legacy-{d}", .{rows.items.len + 1}) else try string(data, "id");
        if (id.len == 0 or index.contains(id)) return error.InvalidSession;
        const parent: ?usize = if (version == 1)
            if (rows.items.len == 0) null else rows.items.len - 1
        else switch (try field(data, "parentId")) {
            .null => null,
            .string => |p| index.get(p) orelse return error.InvalidSession,
            else => return error.InvalidSession,
        };
        try index.put(arena, id, rows.items.len);
        try rows.append(arena, .{ .data = data, .id = id, .kind = kind, .parent = parent });
    }
    const h = header orelse return error.InvalidSession;
    var session = try Session.init(gpa, try string(h, "id"), try string(h, "cwd"));
    errdefer session.deinit();
    session.foreign_source = true;

    var branch: std.ArrayList(Row) = .empty;
    if (tree) {
        branch = rows;
    } else {
        var current: ?usize = if (leaf) |id| index.get(id) orelse return error.UnknownEntry else if (rows.items.len == 0) null else rows.items.len - 1;
        while (current) |i| {
            try branch.append(arena, rows.items[i]);
            current = rows.items[i].parent;
        }
        std.mem.reverse(Row, branch.items);
    }
    const retained = try arena.alloc(?[]const u8, if (tree) rows.items.len else 0);
    var labels: std.StringHashMapUnmanaged(Value) = .empty;
    var last_compaction: ?usize = null;
    // Pi indexes labels and the latest session name across the file. Only
    // retained messages and Pi compaction/branch summaries carry bookmarks;
    // history edits remain local.
    for (rows.items) |row| {
        if (eq(row.kind, "label")) {
            const target = try string(row.data, "targetId");
            try labels.put(arena, target, row.data);
        }
        if (eq(row.kind, "session_info")) {
            const name = row.data.object.get("name") orelse Value.null;
            try session.setName(switch (name) {
                .null => "",
                .string => name.string,
                else => return error.InvalidSession,
            });
        }
    }
    for (branch.items, 0..) |row, i| {
        if (eq(row.kind, "compaction")) last_compaction = i;
    }
    var start: usize = 0;
    if (last_compaction) |i| {
        const compaction = branch.items[i].data;
        if (version == 1) {
            // The original index counted the session header as entry zero.
            const position = try field(compaction, "firstKeptEntryIndex");
            if (position != .integer or position.integer <= 0 or position.integer > i + 1) return error.InvalidCompaction;
            start = @intCast(position.integer - 1);
        } else {
            const first = try string(compaction, "firstKeptEntryId");
            // A self-reference denotes an empty retained prefix. A missing or
            // off-branch reference is not equivalent to "drop all history".
            for (branch.items[0 .. i + 1], 0..) |row, pos| {
                if (eq(row.id, first)) {
                    start = pos;
                    break;
                }
            } else return error.InvalidCompaction;
        }
    }
    // Only edits in the retained context apply; latest edit for a target wins.
    var edits: Edits = .empty;
    var earlier: ?std.DynamicBitSetUnmanaged = null;
    var reset_at = last_compaction;
    for (branch.items[start..], start..) |row, i| {
        if (eq(row.kind, "context_edit")) {
            if (earlier == null) {
                // The compacted prefix still counts as ancestry, not output.
                var seen = try std.DynamicBitSetUnmanaged.initEmpty(arena, rows.items.len);
                for (branch.items[0..i]) |ancestor| seen.set(index.get(ancestor.id).?);
                earlier = seen;
            }
            const target = try string(row.data, "targetId");
            const target_index = index.get(target) orelse return error.InvalidSession;
            if (!earlier.?.isSet(target_index)) return error.InvalidSession;
            const replacement = try field(row.data, "replacement");
            if (replacement != .null) _ = try replacementContent(replacement);
            reset_at = i;
            try edits.put(arena, target, .{ .id = row.id, .replacement = replacement });
        }
        if (earlier) |*seen| seen.set(index.get(row.id).?);
    }
    if (last_compaction) |i| {
        const checkpoint = branch.items[i];
        if (!removed(&edits, checkpoint.id)) {
            try addSummary(&session, arena, checkpoint, "Compaction", try string(checkpoint.data, "summary"));
            try applyProjectedLabel(&session, checkpoint.id, labels.get(checkpoint.id));
        }
    }
    for (branch.items[start..], start..) |row, i| {
        // Parents have been seen already. Discarding inert metadata collapses
        // that edge to its retained ancestor, not to a sibling written later.
        const parent_id = if (tree) blk: {
            retained[i] = if (row.parent) |p| retained[p] else null;
            break :blk retained[i];
        } else session.lastEntryId();
        if (eq(row.kind, "branch_summary")) {
            if (removed(&edits, row.id)) continue;
            const summary = try string(row.data, "summary");
            if (summary.len != 0) {
                try addSummary(&session, arena, row, "Branch", summary);
                try applyProjectedLabel(&session, row.id, labels.get(row.id));
            }
            continue;
        }
        const custom = eq(row.kind, "custom_message");
        if (!custom and !eq(row.kind, "message")) {
            // Metadata is never executed or promoted to provider instructions.
            const skip = [_][]const u8{ "model_change", "session_info", "thinking_level_change", "custom", "usage", "label", "context_edit", "compaction" };
            for (skip) |kind| {
                if (eq(row.kind, kind)) break;
            } else return error.UnsupportedSessionEntry;
            continue;
        }
        const message = if (custom) row.data else try field(row.data, "message");
        const original_role = if (custom) "custom" else try string(message, "role");
        const role = if (version <= 2 and eq(original_role, "hookMessage")) "custom" else original_role;
        // A prior model's system authority/tool permissions must not be inherited.
        if (eq(role, "system")) continue;
        if (eq(role, "assistant")) {
            if (message.object.get("stopReason")) |reason| {
                if (reason != .string) return error.InvalidSession;
                if (eq(reason.string, "aborted") or eq(reason.string, "error")) continue;
            }
        }
        if (eq(role, "bashExecution")) {
            if (removed(&edits, row.id)) continue;
            if (message.object.get("excludeFromContext")) |v| {
                if (v != .bool) return error.InvalidSession;
                if (v.bool) continue;
            }
            if (tree) return error.TreeRequiresProjection;
            try addSummary(&session, arena, row, "Past shell output", try string(message, "output"));
            continue;
        }
        const content = if (edits.get(row.id)) |edit| editing: {
            if (edit.replacement == .null) continue;
            break :editing try replacementContent(edit.replacement);
        } else message.object.get("content") orelse Value.null;
        const reset = message.object.get("piZigContextReset") orelse Value{ .bool = false };
        if (reset != .bool) return error.InvalidSession;
        // A retained pre-compaction response, or an edited prefix, no
        // longer measures the projected conversation. Preserve its cost.
        const stale = if (reset_at) |n| i <= n else false;
        const detached = context != null or (!tree and tree_use == .inspection);
        try addMessage(&session, arena, row, parent_id, role, message, content, reset.bool or stale, detached);
        if (tree) retained[i] = row.id;
        try applyProjectedLabel(&session, row.id, labels.get(row.id));
    }
    if (tree and session.entries.items.len != 0) {
        if (retained[retained.len - 1]) |active| {
            try session.setTip(active);
        } else {
            if (tree_use != .inspection) return error.NoActiveMessage;
            // The latest raw root emitted no message. Keep its empty
            // selection rather than promoting an earlier stored sibling.
            if (session.tip_id) |tip| gpa.free(tip);
            session.tip_id = null;
        }
    }
    if (context) |dest| {
        try record(dest, &session, branch.items, start, last_compaction, &edits, &index);
    } else if (!tree) {
        try captureSelectedUsage(&session, branch.items);
    } else if (branch.items.len != 0) {
        session.noteMissingOriginalHistory();
    }
    session.dirty = false;
    return session;
}

fn captureSelectedUsage(session: *Session, branch: []const Row) !void {
    if (branch.len == 0) return;
    if (branch.len > Session.max_original_import_rows or session.lastEntryId() == null) {
        session.noteMissingOriginalHistory();
        return;
    }
    var cursor: Session.OriginalUsageCursor = .{};
    for (branch) |row| {
        cursor = try session.capturePiOriginal(cursor, row.data, row.kind);
        try session.bindPiOriginal(row.id, cursor);
    }
    session.retainOriginalActiveCursor(cursor);
}

fn applyProjectedLabel(s: *Session, entry_id: []const u8, change: ?Value) !void {
    const metadata = change orelse return;
    const label = metadata.object.get("label") orelse Value.null;
    const stamp = metadata.object.get("timestamp") orelse Value.null;
    // Ignore malformed presentation data, not the conversation.
    if (label == .string and @import("session.zig").validLabel(label.string))
        try s.setLabel(entry_id, label.string, if (stamp == .string) stamp.string else null);
}

fn addSummary(s: *Session, arena: Allocator, row: Row, label: []const u8, text: []const u8) !void {
    const summary = try std.fmt.allocPrint(arena, "[{s} summary]\n{s}", .{ label, text });
    try s.appendProjected(.{ .id = row.id, .parent_id = null, .kind = .summary, .role = "user", .content = summary, .source_stamp = row.stamp() });
}

fn addMessage(s: *Session, arena: Allocator, row: Row, parent_id: ?[]const u8, role: []const u8, msg: Value, content: Value, reset: bool, detached_explanation: bool) !void {
    const assistant = eq(role, "assistant");
    const tool = eq(role, "toolResult");
    if (!assistant and !tool and !eq(role, "user") and !eq(role, "custom")) return error.UnsupportedMessage;
    var text: std.Io.Writer.Allocating = .init(arena);
    var calls: std.Io.Writer.Allocating = .init(arena);
    // Keep the historical display separate from authored RPC text. The
    // existing sidecar is used only for assistant text and user fork rows.
    var rpc_text: ?std.Io.Writer.Allocating = null;
    if (content == .string) {
        try text.writer.writeAll(content.string);
    } else if (content == .array) {
        for (content.array.items) |block| {
            const kind = try string(block, "type");
            if (eq(kind, "text")) {
                const body = try string(block, "text");
                try text.writer.writeAll(body);
                if (rpc_text) |*actual| try actual.writer.writeAll(body);
            } else if (eq(kind, "image")) {
                if ((assistant or eq(role, "user")) and rpc_text == null) {
                    rpc_text = .init(arena);
                    try rpc_text.?.writer.writeAll(text.written());
                }
                try text.writer.writeAll("[image omitted]");
            } else if (eq(kind, "toolCall") and assistant) {
                const args = try field(block, "arguments");
                if (args != .object) return error.InvalidSession;
                try calls.writer.writeByte(if (calls.written().len == 0) '[' else ',');
                try std.json.Stringify.value(.{
                    .id = try string(block, "id"),
                    .type = "function",
                    .function = .{
                        .name = try string(block, "name"),
                        .arguments = try std.json.Stringify.valueAlloc(arena, args, .{}),
                    },
                }, .{}, &calls.writer);
            } else if (!eq(kind, "thinking") and !eq(kind, "redacted_thinking")) {
                return error.UnsupportedContentBlock;
            }
        }
    } else if (content != .null) return error.InvalidSession;
    // Legacy Pi records sometimes have absent or null content. They retain
    // their identity and message position, with no synthesized visible text.
    if (calls.written().len > 0) try calls.writer.writeByte(']');
    const usage_known = msg.object.get("piZigUsageKnown") orelse Value{ .bool = true };
    const time_known = msg.object.get("piZigTimestampKnown") orelse Value{ .bool = true };
    if (time_known != .bool) return error.InvalidSession;
    const cost_known = msg.object.get("piZigCostKnown") orelse Value{ .bool = true };
    if (usage_known != .bool or cost_known != .bool) return error.InvalidSession;
    var usage = if (usage_known.bool) @import("../ai/usage.zig").Usage.parse(msg.object.get("usage"), .pi) else null;
    if (!cost_known.bool) if (usage) |*u| {
        u.cost = null;
    };
    const custom = eq(role, "custom");
    const display = if (custom) msg.object.get("display") orelse Value{ .bool = false } else Value{ .bool = false };
    if (display != .bool) return error.InvalidSession;
    // A capped Pi reply can have tool blocks that were never executed.
    // Keep its length status, but omit those calls from detached inspection.
    // The regular import still checks the original native stop/call invariant.
    const archived_stop = if (detached_explanation and assistant)
        msg.object.get("stopReason") orelse Value.null
    else
        Value.null;
    const omit_capped_calls = archived_stop == .string and eq(archived_stop.string, "length");
    try s.appendProjectedNode(.{
        .id = row.id,
        .source_stamp = row.stamp(),
        .parent_id = parent_id,
        .role = if (tool) "tool" else role,
        .custom_type = if (custom and msg.object.contains("customType")) try string(msg, "customType") else null,
        .display = display.bool,
        .stop_reason = if (assistant and msg.object.contains("stopReason")) try @import("session.zig").StopReason.parse(try string(msg, "stopReason")) else null,
        .content = text.written(),
        .projected_assistant_rpc_text = if (rpc_text) |*actual| actual.written() else null,
        .tool_call_id = if (tool) try string(msg, "toolCallId") else null,
        .tool_calls_json = if (calls.written().len > 0 and !omit_capped_calls) calls.written() else null,
        .tool_name = if (tool and msg.object.contains("toolName")) try string(msg, "toolName") else null,
        .is_error = if (msg.object.get("isError")) |v| v == .bool and v.bool else false,
        .usage = usage,
        .context_reset = reset,
        .api = if (assistant and msg.object.contains("api")) try string(msg, "api") else null,
        .provider = if (assistant and msg.object.contains("provider")) try string(msg, "provider") else null,
        .model = if (assistant and msg.object.contains("model")) try string(msg, "model") else null,
        .duration_ms = if (assistant) try @import("session.zig").durationMs(msg.object.get("durationMs")) else null,
        .timestamp_ms = if (!time_known.bool) null else if (msg.object.get("timestamp")) |v| if (v == .integer) v.integer else null else null,
    });
}

test "Pi assistant image placeholders remain presentation only for the RPC read" {
    const t = std.testing;
    const source =
        \\{"type":"session","version":3,"id":"assistant-image-view","cwd":"."}
        \\{"type":"message","id":"user","parentId":null,"message":{"role":"user","content":"fictional original question"}}
        \\{"type":"message","id":"answer","parentId":"user","message":{"role":"assistant","stopReason":"stop","content":[{"type":"text","text":"before "},{"type":"image","data":"not read"},{"type":"text","text":"after [image omitted]"}]}}
    ;
    var sess = try project(t.allocator, source);
    defer sess.deinit();
    try t.expectEqualStrings("before [image omitted]after [image omitted]", sess.lastAssistantText().?);
    try t.expectEqualStrings("before after [image omitted]", sess.lastAssistantRpcText().?);
}

test "Pi projection preserves bookmarks on retained compaction and branch summaries" {
    const t = std.testing;
    const data =
        \\{"type":"session","version":3,"id":"summary-bookmarks","cwd":"."}
        \\{"type":"message","id":"old-root","parentId":null,"message":{"role":"user","content":"pruned question"}}
        \\{"type":"compaction","id":"old-cp","parentId":"old-root","firstKeptEntryId":"old-root","summary":"older checkpoint"}
        \\{"type":"message","id":"kept","parentId":"old-cp","message":{"role":"user","content":"kept question"}}
        \\{"type":"compaction","id":"cp","parentId":"kept","firstKeptEntryId":"kept","summary":"latest checkpoint"}
        \\{"type":"branch_summary","id":"branch","parentId":"cp","fromId":"old-root","summary":"selected branch summary"}
        \\{"type":"branch_summary","id":"cleared","parentId":"branch","fromId":"old-root","summary":"retained after clear"}
        \\{"type":"branch_summary","id":"unsafe","parentId":"cleared","fromId":"old-root","summary":"retained after invalid label"}
        \\{"type":"branch_summary","id":"stamp","parentId":"unsafe","fromId":"old-root","summary":"retained after invalid stamp"}
        \\{"type":"branch_summary","id":"empty","parentId":"stamp","fromId":"old-root","summary":""}
        \\{"type":"branch_summary","id":"removed","parentId":"empty","fromId":"old-root","summary":"edited away"}
        \\{"type":"context_edit","id":"erase","parentId":"removed","targetId":"removed","replacement":null}
        \\{"type":"message","id":"shell","parentId":"erase","message":{"role":"bashExecution","command":"fictional record","output":"historical output"}}
        \\{"type":"message","id":"answer","parentId":"shell","message":{"role":"assistant","content":"old answer"}}
        \\{"type":"label","id":"label-pruned","parentId":"answer","targetId":"old-cp","label":"pruned bookmark"}
        \\{"type":"label","id":"label-cp-old","parentId":"label-pruned","targetId":"cp","label":"old bookmark","timestamp":"2026-01-02T03:04:01.001Z"}
        \\{"type":"label","id":"label-cp","parentId":"label-cp-old","targetId":"cp","label":"checkpoint bookmark","timestamp":"2026-01-02T03:04:02.002Z"}
        \\{"type":"label","id":"label-kept","parentId":"label-cp","targetId":"kept","label":"ordinary bookmark","timestamp":"2026-01-02T03:04:03.003Z"}
        \\{"type":"label","id":"label-branch","parentId":"label-kept","targetId":"branch","label":"branch bookmark","timestamp":"2026-01-02T03:04:04.004Z"}
        \\{"type":"label","id":"label-clear-old","parentId":"label-branch","targetId":"cleared","label":"then cleared","timestamp":"2026-01-02T03:04:05.005Z"}
        \\{"type":"label","id":"label-safe-old","parentId":"label-clear-old","targetId":"unsafe","label":"do not restore"}
        \\{"type":"label","id":"label-unsafe","parentId":"label-safe-old","targetId":"unsafe","label":"invalid\nlabel"}
        \\{"type":"label","id":"label-stamp","parentId":"label-unsafe","targetId":"stamp","label":"label without stamp","timestamp":"2026-02-30T00:00:00.000Z"}
        \\{"type":"label","id":"label-empty","parentId":"label-stamp","targetId":"empty","label":"empty target"}
        \\{"type":"label","id":"label-removed","parentId":"label-empty","targetId":"removed","label":"removed target"}
        \\{"type":"label","id":"label-shell","parentId":"label-removed","targetId":"shell","label":"still ignored"}
        \\{"type":"branch_summary","id":"inactive","parentId":"kept","fromId":"old-root","summary":"inactive branch"}
        \\{"type":"label","id":"label-inactive","parentId":"inactive","targetId":"inactive","label":"inactive target"}
        \\{"type":"label","id":"label-clear","parentId":"label-inactive","targetId":"cleared","timestamp":"2026-01-02T03:04:06.006Z"}
    ;

    var projected = try projectAt(t.allocator, data, "answer");
    defer projected.deinit();
    const expected_ids = [_][]const u8{ "cp", "kept", "branch", "cleared", "unsafe", "stamp", "shell", "answer" };
    try t.expectEqual(expected_ids.len, projected.entries.items.len);
    var prev_id: ?[]const u8 = null;
    for (projected.entries.items, expected_ids) |projected_row, expected_id| {
        try t.expectEqualStrings(expected_id, projected_row.id);
        try t.expectEqual(prev_id == null, projected_row.parent_id == null);
        if (prev_id) |parent_id| try t.expectEqualStrings(parent_id, projected_row.parent_id.?);
        prev_id = expected_id;
    }
    try t.expectEqualStrings("answer", projected.lastEntryId().?);
    try t.expectEqualStrings("[Compaction summary]\nlatest checkpoint", projected.entry("cp").?.content);
    try t.expectEqualStrings("[Branch summary]\nselected branch summary", projected.entry("branch").?.content);
    try t.expectEqualStrings("[Past shell output summary]\nhistorical output", projected.entry("shell").?.content);
    for ([_][]const u8{ "old-root", "old-cp", "empty", "removed", "inactive" }) |dropped_id| {
        try t.expect(projected.entry(dropped_id) == null);
    }
    for ([_][]const u8{ "cleared", "unsafe", "shell" }) |unlabeled_id| {
        const unlabeled = projected.entry(unlabeled_id).?;
        try t.expect(unlabeled.label == null and unlabeled.label_stamp == null);
    }

    const bookmarks = try projected.labels(t.allocator);
    defer t.allocator.free(bookmarks);
    const expected_bookmarks = [_]struct { id: []const u8, text: []const u8, timestamp: ?[]const u8 }{
        .{ .id = "cp", .text = "checkpoint bookmark", .timestamp = "2026-01-02T03:04:02.002Z" },
        .{ .id = "kept", .text = "ordinary bookmark", .timestamp = "2026-01-02T03:04:03.003Z" },
        .{ .id = "branch", .text = "branch bookmark", .timestamp = "2026-01-02T03:04:04.004Z" },
        .{ .id = "stamp", .text = "label without stamp", .timestamp = null },
    };
    try t.expectEqual(expected_bookmarks.len, bookmarks.len);
    for (bookmarks, expected_bookmarks) |actual, expected| {
        try t.expectEqualStrings(expected.id, actual.entryId);
        try t.expectEqualStrings(expected.text, actual.label);
        try t.expectEqual(expected.timestamp == null, actual.labelTimestamp == null);
        if (expected.timestamp) |timestamp| try t.expectEqualStrings(timestamp, actual.labelTimestamp.?);
    }
    try t.expect(!projected.dirty);
}

test "project the latest edited v3 branch without extension data or private blocks" {
    const gpa = std.testing.allocator;
    const data =
        \\{"type":"session","version":3,"id":"archive","cwd":"here"}
        \\{"type":"message","id":"a","parentId":null,"message":{"role":"user","content":"before"}}
        \\{"type":"message","id":"b","parentId":"a","message":{"role":"assistant","content":"sibling"}}
        \\{"type":"message","id":"c","parentId":"a","message":{"role":"user","content":"original"}}
        \\{"type":"compaction","id":"d","parentId":"c","firstKeptEntryId":"c","summary":"historical"}
        \\{"type":"message","id":"e","parentId":"d","message":{"role":"assistant","content":[{"type":"thinking","thinking":"hidden"},{"type":"toolCall","id":"t","name":"read","arguments":{"path":"file.txt"}}]}}
        \\{"type":"message","id":"f","parentId":"e","message":{"role":"toolResult","toolCallId":"t","content":[{"type":"text","text":"tool text"}]}}
        \\{"type":"context_edit","id":"g","parentId":"f","targetId":"c","replacement":{"content":"revised"}}
        \\{"type":"custom","id":"h","parentId":"g","data":"internal"}
        \\{"type":"session_info","id":"i","parentId":"h","name":"Sample"}
    ;
    var sess = try project(gpa, data);
    defer sess.deinit();
    try std.testing.expect(sess.foreign_source);
    try std.testing.expectEqualStrings("Sample", sess.name);
    try std.testing.expectEqual(@as(usize, 4), sess.entries.items.len);
    try std.testing.expectEqualStrings("revised", sess.entries.items[1].content);
    try std.testing.expectEqualStrings("tool text", sess.entries.items[3].content);
    try std.testing.expectEqualStrings("t", sess.entries.items[3].tool_call_id.?);
    const native = try sess.toJsonl(gpa);
    defer gpa.free(native);
    for ([_][]const u8{ "hidden", "original", "before", "sibling", "internal" }) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, native, needle) == null);
    }
    try std.testing.expect(std.mem.indexOf(u8, native, "file.txt") != null);
}

test "v1 migration counts the header and v2 hookMessage is text, never executable" {
    const gpa = std.testing.allocator;
    const v1 =
        \\{"type":"session","id":"legacy","cwd":"."}
        \\{"type":"message","message":{"role":"user","content":"hidden"}}
        \\{"type":"message","message":{"role":"assistant","content":"keep this"}}
        \\{"type":"compaction","summary":"short","firstKeptEntryIndex":2}
        \\{"type":"message","message":{"role":"hookMessage","content":"hook result"}}
    ;
    var first = try project(gpa, v1);
    defer first.deinit();
    try std.testing.expectEqual(@as(usize, 3), first.entries.items.len);
    try std.testing.expectEqualStrings("keep this", first.entries.items[1].content);
    try std.testing.expectEqualStrings("hook result", first.entries.items[2].content);
    const v2 =
        \\{"type":"session","version":2,"id":"legacy","cwd":"."}
        \\{"type":"message","id":"a","parentId":null,"message":{"role":"hookMessage","content":"inert"}}
    ;
    var second = try project(gpa, v2);
    defer second.deinit();
    try std.testing.expectEqualStrings("inert", second.entries.items[0].content);
    try std.testing.expectEqualStrings("custom", second.entries.items[0].role);
    try std.testing.expect(second.entries.items[0].hiddenCustom());
    try std.testing.expectError(error.InvalidCompaction, project(gpa, v2 ++ "\n" ++
        \\{"type":"compaction","id":"b","parentId":"a","firstKeptEntryId":"missing","summary":"x"}
    ));
}

test "Pi provenance shares canonical message kinds and owns other retained kinds" {
    const gpa = std.testing.allocator;
    const data =
        \\{"type":"session","version":3,"id":"owned-provenance","cwd":"."}
        \\{"type":"message","id":"first","parentId":null,"message":{"role":"user","content":"original"}}
        \\{"type":"message","id":"sibling","parentId":"first","message":{"role":"assistant","content":"not selected"}}
        \\{"type":"message","id":"second","parentId":"first","message":{"role":"assistant","content":"kept"}}
        \\{"type":"label","id":"label-record","parentId":"second","targetId":"second","label":"reviewed"}
        \\{"type":"context_edit","id":"edit","parentId":"label-record","targetId":"first","replacement":{"content":"revised"}}
    ;
    const raw = try gpa.dupe(u8, data);
    defer gpa.free(raw);
    var ctx: Context = undefined;
    var sess = try explain(gpa, raw, "edit", &ctx);
    defer sess.deinit();
    defer ctx.deinit();
    @memset(raw, 0);

    try std.testing.expectEqualStrings("edit", ctx.selected_leaf.?);
    const entries = ctx.entries;
    try std.testing.expectEqual(@as(usize, 4), entries.len);
    for (entries, [_][]const u8{ "first", "second", "label-record", "edit" }, [_]usize{ 0, 2, 3, 4 }) |entry, id, source_index| {
        try std.testing.expectEqualStrings(id, entry.id);
        try std.testing.expectEqual(source_index, entry.source_index);
    }
    try std.testing.expectEqualStrings("message", entries[0].kind);
    try std.testing.expectEqualStrings("message", entries[1].kind);
    try std.testing.expect(entries[0].kind.ptr == entries[1].kind.ptr);
    try std.testing.expectEqualStrings("label", entries[2].kind);
    try std.testing.expectEqualStrings("context_edit", entries[3].kind);
    try std.testing.expectEqualStrings("edit", entries[0].edit_id.?);
    for (entries[1..]) |entry| try std.testing.expect(entry.edit_id == null);
    try std.testing.expectEqual(@as(?usize, 0), entries[0].message_index);
    try std.testing.expectEqual(@as(?usize, 1), entries[1].message_index);
    try std.testing.expect(entries[2].message_index == null and entries[3].message_index == null);

    try std.testing.expectEqual(@as(usize, 2), sess.entries.items.len);
    try std.testing.expectEqualStrings("first", sess.entries.items[0].id);
    try std.testing.expectEqualStrings("revised", sess.entries.items[0].content);
    try std.testing.expectEqualStrings("second", sess.entries.items[1].id);
    try std.testing.expectEqualStrings("kept", sess.entries.items[1].content);
}

test "Pi projection checks the physical row bound before decoding an excess row" {
    const t = std.testing;
    const gpa = t.allocator;
    const header = "{\"type\":\"session\",\"id\":\"cap-fixture\",\"cwd\":\".\"}\n";
    const first_row = "{\"type\":\"message\",\"message\":{\"role\":\"user\",\"content\":\"selected\"}}\n";
    const inert_row = "{\"type\":\"custom\"}\n";
    const blank_tail = " \t\r\n\n";
    const invalid_type = "{\"type\":9}\n";
    const inert_count: usize = 131_071;
    const head = header ++ first_row;
    const admitted_bytes = head.len + inert_count * inert_row.len + blank_tail.len;
    try t.expectEqual(@as(usize, 2_359_397), admitted_bytes);
    try t.expectEqual(@as(usize, 2_359_408), admitted_bytes + invalid_type.len);
    try t.expect(admitted_bytes + invalid_type.len < Session.max_session_bytes);

    // The same malformed row is still an error in the admitted prefix.
    try t.expectError(error.InvalidSession, Session.parseArchive(gpa, header ++ invalid_type, .active));

    const raw = try gpa.alloc(u8, admitted_bytes + invalid_type.len);
    defer gpa.free(raw);
    @memcpy(raw[0..head.len], head);
    var offset: usize = head.len;
    for (0..inert_count) |_| {
        @memcpy(raw[offset..][0..inert_row.len], inert_row);
        offset += inert_row.len;
    }
    @memcpy(raw[offset..admitted_bytes], blank_tail);
    @memcpy(raw[admitted_bytes..], invalid_type);

    // Exactly 131,072 nonblank rows follow the header, but only the first
    // row belongs to this explicitly selected legacy branch.
    const view: Session.ArchiveView = .{ .leaf = "legacy-1" };
    {
        var selected = try Session.parseArchive(gpa, raw[0..admitted_bytes], view);
        defer selected.deinit();
        try t.expectEqual(@as(usize, 1), selected.entries.items.len);
        try t.expectEqualStrings("legacy-1", selected.lastEntryId().?);
        try t.expectEqualStrings("selected", selected.entries.items[0].content);
    }
    try t.expectError(error.SessionTooLarge, Session.parseArchive(gpa, raw, view));
}
