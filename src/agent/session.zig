//! JSONL tree session: header + messages, fork, branch tip, auto-save dir.
const std = @import("std");
const Io = std.Io;
const Usage = @import("../ai/usage.zig").Usage;
const accounting = @import("accounting.zig");

const usage_evidence = @import("usage_evidence.zig");
const live_usage = @import("live_usage.zig");
/// Compaction keeps the source branch for navigation. Its synthetic summary
/// and retained copies are context, not new messages or provider requests.
pub const EntryKind = enum { message, summary, replay };

pub fn iso(a: std.mem.Allocator, ms: i64) ![]const u8 {
    if (ms < 0 or ms > 253402300799999) return error.InvalidTimestamp;
    const positive: u64 = @intCast(ms);
    const seconds = std.time.epoch.EpochSeconds{ .secs = positive / 1000 };
    const date = seconds.getEpochDay().calculateYearDay();
    const md = date.calculateMonthDay();
    const time = seconds.getDaySeconds();
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        date.year, md.month.numeric(), md.day_index + 1, time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute(), positive % 1000,
    });
}

/// A label is inert navigation metadata, never an agent or provider message.
pub fn validLabel(label: []const u8) bool {
    if (label.len == 0 or label.len > 256 or std.mem.trim(u8, label, " \t").len == 0) return false;
    const view = std.unicode.Utf8View.init(label) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| switch (cp) {
        0...31, 127...159, 0x2028...0x202e, 0x2066...0x2069 => return false,
        else => {},
    };
    return true;
}

/// Validate new display names at the input boundary. Names loaded from
/// an existing archive are not silently rewritten. An embedding may clear
/// a name explicitly; the interactive/RPC set-name commands may not.
pub fn displayName(raw: []const u8, allow_empty: bool) ![]const u8 {
    const value = @import("command_space.zig").trim(raw);
    if (value.len == 0 and allow_empty) return value;
    if (!validLabel(value)) return error.InvalidSessionName;
    return value;
}

/// CLI titles are stored and compared literally, not trimmed like /name.
pub fn validateLiteralName(raw: []const u8) !void {
    if (!validLabel(raw) or @import("command_space.zig").trim(raw).len == 0) return error.InvalidSessionName;
}

pub fn isoTimestamp(value: ?[]const u8) ?[24]u8 {
    const text = value orelse return null;
    const shape = "0000-00-00T00:00:00.000Z";
    if (text.len != shape.len) return null;
    for (shape, text) |pattern, c| {
        if (pattern == '0') {
            if (!std.ascii.isDigit(c)) return null;
        } else if (pattern != c) return null;
    }
    const year = std.fmt.parseInt(u16, text[0..4], 10) catch return null;
    const month = std.fmt.parseInt(u8, text[5..7], 10) catch return null;
    const day = std.fmt.parseInt(u8, text[8..10], 10) catch return null;
    const hour = std.fmt.parseInt(u8, text[11..13], 10) catch return null;
    const minutes = std.fmt.parseInt(u8, text[14..16], 10) catch return null;
    const seconds = std.fmt.parseInt(u8, text[17..19], 10) catch return null;
    const leap = year % 4 == 0 and (year % 100 != 0 or year % 400 == 0);
    const max: u8 = switch (month) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if (leap) @as(u8, 29) else 28,
        else => return null,
    };
    if (year == 0 or day == 0 or day > max or hour > 23 or minutes > 59 or seconds > 59) return null;
    return text[0..24].*;
}

pub fn durationMs(value: ?std.json.Value) !?f64 {
    const raw = value orelse return null;
    const ms: f64 = switch (raw) {
        .integer => @floatFromInt(raw.integer),
        .float => raw.float,
        .null => return null,
        else => return error.InvalidDuration,
    };
    if (!std.math.isFinite(ms) or ms < 0) return error.InvalidDuration;
    return ms;
}

/// Native requests reject truncation before executing any calls. An
/// existing archive can still contain a partial text answer. Keep that
/// distinction when it is exported rather than inventing a normal stop.
pub const StopReason = enum {
    stop,
    length,
    toolUse,
    aborted,
    @"error",

    pub fn failure(self: StopReason) bool {
        return self == .aborted or self == .@"error";
    }

    pub fn parse(raw: []const u8) !StopReason {
        if (std.mem.eql(u8, raw, "pending") or std.mem.eql(u8, raw, "deferred")) return error.IncompleteProviderSession;
        return std.meta.stringToEnum(StopReason, raw) orelse error.UnsupportedStopReason;
    }
};

pub const SessionEntry = struct {
    kind: EntryKind = .message,
    id: []const u8,
    parent_id: ?[]const u8,
    role: []const u8,
    content: []const u8,
    /// In-memory authored text for imported assistant rows whose display also
    /// contains a synthetic image placeholder. Null uses content; empty is real.
    projected_assistant_rpc_text: ?[]const u8 = null,
    tool_call_id: ?[]const u8 = null,
    tool_calls_json: ?[]const u8 = null,
    tool_name: ?[]const u8 = null,
    is_error: bool = false,
    stop_reason: ?StopReason = null,
    usage: ?Usage = null,
    /// Historical counts survive projection but no longer measure the active
    /// prompt. A later completion can establish a fresh context anchor.
    context_reset: bool = false,
    // Custom context is a separate session role, not a user-authored draft.
    // The model still receives its text, but presentation is opt-in.
    custom_type: ?[]const u8 = null,
    display: bool = false,
    timestamp_ms: ?i64 = null,
    /// Monotonic request duration. Absent for legacy entries and non-assistants.
    duration_ms: ?f64 = null,
    /// Pi records the append time separately from the message timestamp.
    source_stamp: ?[24]u8 = null,
    label: ?[]const u8 = null,
    label_stamp: ?[24]u8 = null,
    api: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    /// Provider-specific opaque replay data. Never saved, exported or sent over RPC.
    continuation: ?[]const u8 = null,

    /// A compacted replay can still be a valid explicit branch anchor.
    /// Discovery lists only the original authored copy of a user message.
    pub fn canForkBefore(self: *const SessionEntry) bool {
        return self.kind != .summary and std.mem.eql(u8, self.role, "user");
    }

    pub fn hiddenCustom(self: *const SessionEntry) bool {
        return !self.display and std.mem.eql(u8, self.role, "custom");
    }

    pub fn entryTimestamp(self: *const SessionEntry, a: std.mem.Allocator) !?[]const u8 {
        if (self.source_stamp) |*stamp| return stamp[0..];
        const ms = self.timestamp_ms orelse return null;
        return iso(a, ms) catch |err| switch (err) {
            error.InvalidTimestamp => null,
            else => return err,
        };
    }

    fn usageSource(self: *const SessionEntry) ?accounting.Source {
        if (self.kind != .message) return null;
        if (std.mem.eql(u8, self.role, "assistant")) return .assistant;
        if (std.mem.eql(u8, self.role, "tool") and self.usage != null) return .toolResult;
        return null;
    }

    pub fn stopReason(self: *const SessionEntry) ?StopReason {
        if (!std.mem.eql(u8, self.role, "assistant")) return null;
        return self.stop_reason orelse if (self.tool_calls_json != null) StopReason.toolUse else StopReason.stop;
    }

    /// An explicitly typed assistant failure is readable locally, but
    /// never a prompt context record or a compaction excerpt.
    pub fn terminalDiagnostic(self: *const SessionEntry) bool {
        return if (self.stop_reason) |reason| reason.failure() else false;
    }

    fn clone(self: SessionEntry, gpa: std.mem.Allocator) !SessionEntry {
        const id = try gpa.dupe(u8, self.id);
        errdefer gpa.free(id);
        const parent_id = if (self.parent_id) |v| try gpa.dupe(u8, v) else null;
        errdefer if (parent_id) |v| gpa.free(v);
        const role = try gpa.dupe(u8, self.role);
        errdefer gpa.free(role);
        const content = try gpa.dupe(u8, self.content);
        errdefer gpa.free(content);
        const assistant_rpc_text = if (self.projected_assistant_rpc_text) |v| try gpa.dupe(u8, v) else null;
        errdefer if (assistant_rpc_text) |v| gpa.free(v);
        const tool_call_id = if (self.tool_call_id) |v| try gpa.dupe(u8, v) else null;
        errdefer if (tool_call_id) |v| gpa.free(v);
        const tool_name = if (self.tool_name) |v| try gpa.dupe(u8, v) else null;
        errdefer if (tool_name) |v| gpa.free(v);
        const api = if (self.api) |v| try gpa.dupe(u8, v) else null;
        errdefer if (api) |v| gpa.free(v);
        const provider = if (self.provider) |v| try gpa.dupe(u8, v) else null;
        errdefer if (provider) |v| gpa.free(v);
        const model = if (self.model) |v| try gpa.dupe(u8, v) else null;
        errdefer if (model) |v| gpa.free(v);
        const label = if (self.label) |v| try gpa.dupe(u8, v) else null;
        errdefer if (label) |v| gpa.free(v);
        const custom_type = if (self.custom_type) |v| try gpa.dupe(u8, v) else null;
        errdefer if (custom_type) |v| gpa.free(v);
        const continuation = if (self.continuation) |v| try gpa.dupe(u8, v) else null;
        errdefer if (continuation) |v| gpa.free(v);
        return .{
            .kind = self.kind,
            .api = api,
            .provider = provider,
            .model = model,
            .continuation = continuation,
            .tool_name = tool_name,
            .is_error = self.is_error,
            .stop_reason = self.stop_reason,
            .usage = self.usage,
            .context_reset = self.context_reset,
            .custom_type = custom_type,
            .display = self.display,
            .timestamp_ms = self.timestamp_ms,
            .duration_ms = self.duration_ms,
            .source_stamp = self.source_stamp,
            .label = label,
            .label_stamp = self.label_stamp,
            .id = id,
            .parent_id = parent_id,
            .role = role,
            .content = content,
            .projected_assistant_rpc_text = assistant_rpc_text,
            .tool_call_id = tool_call_id,
            .tool_calls_json = if (self.tool_calls_json) |v| try gpa.dupe(u8, v) else null,
        };
    }

    pub fn deinit(self: *SessionEntry, gpa: std.mem.Allocator) void {
        gpa.free(self.id);
        if (self.parent_id) |p| gpa.free(p);
        gpa.free(self.role);
        if (self.custom_type) |v| gpa.free(v);
        gpa.free(self.content);
        if (self.projected_assistant_rpc_text) |v| gpa.free(v);
        if (self.api) |v| gpa.free(v);
        if (self.provider) |v| gpa.free(v);
        if (self.model) |v| gpa.free(v);
        if (self.continuation) |t| gpa.free(t);
        if (self.label) |t| gpa.free(t);
        if (self.tool_name) |t| gpa.free(t);
        if (self.tool_call_id) |t| gpa.free(t);
        if (self.tool_calls_json) |t| gpa.free(t);
        self.* = undefined;
    }
};

pub const SessionInfo = struct {
    path: []const u8,
    id: []const u8,
    name: []const u8,
    mtime_ns: i96 = 0,
    /// Only the native header picker can supply a title-edit generation.
    picker_title_stat: ?Io.File.Stat = null,
    /// Populated by explicit content discovery, never by header listing.
    message_count: ?usize = null,
    first_message: ?[]const u8 = null,
    match: ?Match = null,
    /// Separate fields may satisfy different terms. Do not invent a single
    /// location for such a result. Internal score in tenths, lower is better.
    selector_score: ?i64 = null,

    /// Location only: never copy matched conversation text into a listing.
    pub const Match = struct {
        source: enum { name, id, user, assistant, custom },
        offsetBytes: usize,
        /// One-based row of the active transcript, including omissions.
        row: ?usize = null,
        /// Only bounded, portable IDs are included. This is not a path.
        entryId: ?[]const u8 = null,
    };

    pub const Display = struct {
        type: []const u8 = "session",
        id: []const u8,
        name: []const u8,
        path: []const u8,
        modifiedMs: i96,
        messageCount: ?usize,
        firstMessage: ?[]const u8,
        match: ?Match,
        selectorScore: ?f64 = null,
    };

    pub fn display(self: SessionInfo) Display {
        return .{
            .id = self.id,
            .name = self.name,
            .path = self.path,
            .modifiedMs = @divTrunc(self.mtime_ns, 1_000_000),
            .messageCount = self.message_count,
            .firstMessage = self.first_message,
            .match = self.match,
            .selectorScore = if (self.selector_score) |v| @as(f64, @floatFromInt(v)) / 10.0 else null,
        };
    }

    pub fn deinit(self: *SessionInfo, gpa: std.mem.Allocator) void {
        if (self.first_message) |text| gpa.free(text);
        if (self.match) |hit| if (hit.entryId) |id| gpa.free(id);
        gpa.free(self.path);
        gpa.free(self.id);
        gpa.free(self.name);
        self.* = undefined;
    }
};

pub const max_session_header_bytes = 64 * 1024;

pub const HeaderSnapshot = struct {
    pub const Format = enum { native, pi };

    format: Format,
    id: []const u8,
    cwd: []const u8,
    name: ?[]const u8,
    parent_session: ?[]const u8,
    /// The stored text, if present; not a synthesized time.
    timestamp: ?[]const u8,
    version: ?u32,
    memory: std.heap.ArenaAllocator,

    pub fn deinit(self: *HeaderSnapshot) void {
        self.memory.deinit();
        self.* = undefined;
    }
};

fn firstArchiveHeader(bytes: []const u8) ![]const u8 {
    const clipped = bytes.len > max_session_header_bytes;
    var prefix = bytes[0..@min(bytes.len, max_session_header_bytes)];
    while (prefix.len != 0) {
        const lf = std.mem.indexOfScalar(u8, prefix, '\n');
        if (lf == null and clipped) return error.SessionHeaderTooLarge;
        const line = std.mem.trim(u8, prefix[0..(lf orelse prefix.len)], " \t\r");
        if (line.len != 0) return line;
        if (lf) |i| {
            prefix = prefix[i + 1 ..];
        } else break;
    }
    return if (clipped) error.SessionHeaderTooLarge else error.InvalidSession;
}

/// Read the first nonblank record only. Paths are returned as inert text;
/// the rest of the archive is neither opened, parsed nor trusted.
pub fn inspectJsonlHeader(gpa: std.mem.Allocator, bytes: []const u8) !HeaderSnapshot {
    const line = try firstArchiveHeader(bytes);
    @import("../ai/wire.zig").checkJson(gpa, line) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidSession,
    };
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, line, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidSession,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidSession;
    const obj = parsed.value.object;
    const kind = try string(obj, "type");
    const format: HeaderSnapshot.Format = if (std.mem.eql(u8, kind, "header")) .native else if (std.mem.eql(u8, kind, "session")) .pi else return error.InvalidSession;
    const id = try string(obj, "id");
    if (id.len == 0) return error.InvalidSession;
    const cwd = try string(obj, "cwd");
    const name = try optionalString(obj, "name");
    const parent = try optionalString(obj, "parentSession");
    const timestamp = try optionalString(obj, "timestamp");
    const version: ?u32 = if (obj.get("version")) |value| switch (value) {
        .null => null,
        .integer => std.math.cast(u32, value.integer) orelse return error.InvalidSession,
        else => return error.InvalidSession,
    } else null;
    var memory = std.heap.ArenaAllocator.init(gpa);
    errdefer memory.deinit();
    const a = memory.allocator();
    return .{
        .format = format,
        .id = try a.dupe(u8, id),
        .cwd = try a.dupe(u8, cwd),
        .name = if (name) |v| try a.dupe(u8, v) else null,
        .parent_session = if (parent) |v| try a.dupe(u8, v) else null,
        .timestamp = if (timestamp) |v| try a.dupe(u8, v) else null,
        .version = version,
        .memory = memory,
    };
}

test "archive header inspection owns metadata and ignores the later transcript" {
    const t = std.testing;
    const gpa = t.allocator;
    var native = header: {
        const bytes = try gpa.dupe(u8, "\t\r\n{\"type\":\"header\",\"id\":\"native-id\",\"name\":\"Local session\",\"cwd\":\"../inert\",\"parentSession\":\"../inert-parent.jsonl\"}\r\nnot a recognized transcript body");
        defer gpa.free(bytes);
        break :header try inspectJsonlHeader(gpa, bytes);
    };
    defer native.deinit();
    try t.expectEqual(HeaderSnapshot.Format.native, native.format);
    try t.expectEqualStrings("native-id", native.id);
    try t.expectEqualStrings("../inert", native.cwd);
    try t.expectEqualStrings("Local session", native.name.?);
    try t.expectEqualStrings("../inert-parent.jsonl", native.parent_session.?);
    try t.expect(native.timestamp == null and native.version == null);

    var original = try inspectJsonlHeader(gpa, "{\"type\":\"session\",\"id\":\"pi-id\",\"cwd\":\"/fictional\",\"version\":3,\"timestamp\":\"2026-12-15T00:00:00.000Z\"}");
    defer original.deinit();
    try t.expectEqual(HeaderSnapshot.Format.pi, original.format);
    try t.expectEqual(@as(?u32, 3), original.version);
    try t.expectEqualStrings("2026-12-15T00:00:00.000Z", original.timestamp.?);
    try t.expect(original.name == null);
}

test "archive header inspection bounds the first complete record" {
    const t = std.testing;
    const gpa = t.allocator;
    try t.expectError(error.InvalidSession, inspectJsonlHeader(gpa, "\r\n{\"type\":\"message\",\"id\":\"x\",\"cwd\":\".\"}"));
    try t.expectError(error.InvalidSession, inspectJsonlHeader(gpa, "{\"type\":\"header\",\"id\":\"\",\"cwd\":\".\"}"));
    try t.expectError(error.InvalidSession, inspectJsonlHeader(gpa, "{\"type\":\"header\",\"id\":\"one\",\"id\":\"two\",\"cwd\":\".\"}"));
    const wide = try gpa.alloc(u8, max_session_header_bytes + 1);
    defer gpa.free(wide);
    @memset(wide, ' ');
    try t.expectError(error.SessionHeaderTooLarge, inspectJsonlHeader(gpa, wide));
    const small = "{\"type\":\"header\",\"id\":\"first\",\"cwd\":\".\"}\n";
    @memcpy(wide[0..small.len], small);
    var h = try inspectJsonlHeader(gpa, wide);
    defer h.deinit();
    try t.expectEqualStrings("first", h.id);
}

// Implementation entry for SDK detached tree inspection only.
pub fn parseArchiveTreeForInspection(gpa: std.mem.Allocator, raw: []const u8) !Session {
    if (raw.len > Session.max_session_bytes) return error.SessionTooLarge;
    var loaded = try Session.parseAtWithTreeUse(gpa, raw, null, true, .inspection);
    loaded.foreign_source = true;
    return loaded;
}

// Implementation entry for the SDK detached, redacted transcript only.
pub fn inspectArchiveTranscript(gpa: std.mem.Allocator, raw: []const u8, leaf: ?[]const u8) !@import("transcript.zig").Snapshot {
    const view: Session.ArchiveView = if (leaf) |id| .{ .leaf = id } else .active;
    var loaded = try Session.parseArchiveForUse(gpa, raw, view, .inspection);
    defer loaded.deinit();
    return @import("transcript.zig").snapshotArchive(gpa, &loaded);
}

pub const Session = struct {
    gpa: std.mem.Allocator,
    id: []const u8,
    cwd: []const u8,
    name: []const u8,
    /// Metadata only. Never resolve or open a parent automatically.
    parent_session: ?[]const u8 = null,
    /// Active leaf tip for tree navigation (entry id).
    tip_id: ?[]const u8 = null,
    entries: std.ArrayList(SessionEntry),
    next_seq: u64 = 1,
    /// Keys borrow stable ID allocations, not the movable ArrayList storage.
    index: std.StringHashMapUnmanaged(usize) = .empty,
    dirty: bool = false,
    saved_hash: ?[32]u8 = null,
    foreign_source: bool = false,
    original_usage: live_usage.Ledger = .{},

    pub fn init(gpa: std.mem.Allocator, id: []const u8, cwd: []const u8) !Session {
        const id_copy = try gpa.dupe(u8, id);
        errdefer gpa.free(id_copy);
        const cwd_copy = try gpa.dupe(u8, cwd);
        errdefer gpa.free(cwd_copy);
        return .{
            .gpa = gpa,
            .id = id_copy,
            .cwd = cwd_copy,
            .name = try gpa.dupe(u8, ""),
            .tip_id = null,
            .entries = .empty,
            .next_seq = 1,
        };
    }

    pub fn deinit(self: *Session) void {
        self.original_usage.deinit(self.gpa);
        self.index.deinit(self.gpa);
        for (self.entries.items) |*e| e.deinit(self.gpa);
        self.entries.deinit(self.gpa);
        self.gpa.free(self.id);
        self.gpa.free(self.cwd);
        self.gpa.free(self.name);
        if (self.parent_session) |p| self.gpa.free(p);
        if (self.tip_id) |t| self.gpa.free(t);
        self.* = undefined;
    }

    pub fn setParent(self: *Session, path: []const u8) !void {
        if (path.len == 0 or path.len > 32768 or std.mem.indexOfAny(u8, path, "\x00\r\n") != null or
            !std.unicode.utf8ValidateSlice(path)) return error.InvalidParentSession;
        const copy = try self.gpa.dupe(u8, path);
        if (self.parent_session) |p| self.gpa.free(p);
        self.parent_session = copy;
        self.dirty = true;
    }

    /// Rebind only a newly created local copy to the actual invoking
    /// project. Archival cwd stays inert; this never changes process cwd.
    fn rebindCopyToProject(self: *Session, cwd: []const u8) !void {
        const copy = try self.gpa.dupe(u8, cwd);
        self.gpa.free(self.cwd);
        self.cwd = copy;
        self.dirty = true;
    }

    pub fn setName(self: *Session, name: []const u8) !void {
        const copy = try self.gpa.dupe(u8, name);
        self.gpa.free(self.name);
        self.name = copy;
        self.dirty = true;
    }

    pub fn entry(self: *const Session, id: []const u8) ?*const SessionEntry {
        return &self.entries.items[self.index.get(id) orelse return null];
    }

    pub fn setLabel(self: *Session, id: []const u8, label: ?[]const u8, stamp: ?[]const u8) !void {
        const index = self.index.get(id) orelse return error.UnknownEntry;
        const target = &self.entries.items[index];
        if (label) |v| if (!validLabel(v)) return error.InvalidLabel;
        const next = if (label) |v| try self.gpa.dupe(u8, v) else null;
        if (target.label) |previous| self.gpa.free(previous);
        target.label = next;
        target.label_stamp = if (label != null) isoTimestamp(stamp) else null;
        self.dirty = true;
    }

    pub fn labelNow(self: *Session, io: Io, id: []const u8, label: ?[]const u8) !void {
        const stamp = try iso(self.gpa, @intCast(Io.Timestamp.now(io, .real).toMilliseconds()));
        defer self.gpa.free(stamp);
        try self.setLabel(id, label, stamp);
    }

    pub const Bookmark = struct {
        entryId: []const u8,
        label: []const u8,
        labelTimestamp: ?[]const u8,
    };

    /// Borrows the session's label text. The list itself belongs to the caller.
    pub fn labels(self: *const Session, gpa: std.mem.Allocator) ![]Bookmark {
        var found: std.ArrayList(Bookmark) = .empty;
        errdefer found.deinit(gpa);
        for (self.entries.items) |*item| {
            const text = item.label orelse continue;
            try found.append(gpa, .{
                .entryId = item.id,
                .label = text,
                .labelTimestamp = if (item.label_stamp) |*stamp| stamp[0..] else null,
            });
        }
        return found.toOwnedSlice(gpa);
    }

    pub fn setTip(self: *Session, entry_id: []const u8) !void {
        if (!self.index.contains(entry_id)) return error.UnknownEntry;
        const copy = try self.gpa.dupe(u8, entry_id);
        if (self.tip_id) |t| self.gpa.free(t);
        self.tip_id = copy;
        self.original_usage.clearSelected();
        self.dirty = true;
    }

    /// Require parents to have been written first. This also rules out cycles.
    fn addEntry(self: *Session, source: SessionEntry) !void {
        if (source.id.len == 0 or self.index.contains(source.id)) return error.InvalidSession;
        if (source.label) |v| if (!validLabel(v)) return error.InvalidLabel;
        if (std.mem.eql(u8, source.role, "custom")) {
            if (source.tool_call_id != null or source.tool_name != null or source.tool_calls_json != null) return error.InvalidSession;
        } else if (source.custom_type != null or source.display) return error.InvalidSession;
        if (source.stop_reason) |reason| {
            if (!std.mem.eql(u8, source.role, "assistant") or ((reason == .toolUse) != (source.tool_calls_json != null))) return error.InvalidStopReason;
            // Replay already drops failed assistant records. Require that
            // invariant when admitting these two exact native outcomes;
            // diagnostics cannot carry a tool result or provider continuation.
            if (reason.failure() and (!source.is_error or source.kind == .summary or
                source.tool_call_id != null or source.tool_name != null or source.continuation != null)) return error.InvalidStopReason;
        }
        if (source.duration_ms) |ms| if (!std.math.isFinite(ms) or ms < 0 or !std.mem.eql(u8, source.role, "assistant")) return error.InvalidDuration;
        if (source.source_stamp) |stamp| if (isoTimestamp(&stamp) == null) return error.InvalidTimestamp;
        if (source.label_stamp) |stamp| if (isoTimestamp(&stamp) == null) return error.InvalidTimestamp;
        if (source.parent_id) |id| if (!self.index.contains(id)) return error.InvalidSession;
        try self.entries.ensureUnusedCapacity(self.gpa, 1);
        try self.index.ensureUnusedCapacity(self.gpa, 1);
        const copy = try source.clone(self.gpa);
        self.index.putAssumeCapacityNoClobber(copy.id, self.entries.items.len);
        self.entries.appendAssumeCapacity(copy);
    }

    pub fn appendMessage(
        self: *Session,
        parent_id: ?[]const u8,
        role: []const u8,
        content: []const u8,
        tool_call_id: ?[]const u8,
        tool_calls_json: ?[]const u8,
    ) ![]const u8 {
        return self.append(.{ .id = "", .parent_id = parent_id, .role = role, .content = content, .tool_call_id = tool_call_id, .tool_calls_json = tool_calls_json });
    }

    pub fn append(self: *Session, source: SessionEntry) ![]const u8 {
        if (self.next_seq >= std.math.maxInt(i64)) return error.SessionTooLarge;
        const id = try std.fmt.allocPrint(self.gpa, "m{d}", .{self.next_seq});
        errdefer self.gpa.free(id);
        var record = source;
        record.id = id;
        const receipt = try self.prepareOriginalAppend(&record);
        try self.addEntry(record);
        self.commitOriginalAppend(self.entries.items.len - 1, receipt);
        self.next_seq += 1;
        if (self.tip_id) |t| self.gpa.free(t);
        self.tip_id = id;
        self.dirty = true;
        // Callers may use the returned reference after changing the active tip.
        return self.entries.items[self.entries.items.len - 1].id;
    }

    fn nextAfter(current: u64, id: []const u8) !u64 {
        if (id.len < 2 or id[0] != 'm') return current;
        const n = std.fmt.parseInt(u64, id[1..], 10) catch return current;
        if (n >= std.math.maxInt(i64)) return error.InvalidSession;
        return @max(current, n + 1);
    }

    /// Preserve surviving Pi row IDs. Rewire only the parent chain after
    /// filtering metadata, edits and omitted branches. Advance local mN IDs
    /// so a renamed archive or a sparse history cannot collide on append.
    pub fn appendProjected(self: *Session, source: SessionEntry) !void {
        var record = source;
        record.parent_id = self.lastEntryId();
        try self.appendProjectedNode(record);
    }

    /// Full-tree conversion supplies the nearest retained message parent.
    /// Normal imports use appendProjected to flatten a single ancestry.
    pub fn appendProjectedNode(self: *Session, source: SessionEntry) !void {
        if (!self.foreign_source or !validLabel(source.id)) return error.InvalidSession;
        const next = try nextAfter(self.next_seq, source.id);
        const tip = try self.gpa.dupe(u8, source.id);
        errdefer self.gpa.free(tip);
        try self.addEntry(source);
        if (self.tip_id) |prev| self.gpa.free(prev);
        self.tip_id = tip;
        self.original_usage.clearSelected();
        self.next_seq = next;
    }

    pub const PendingInput = struct {
        count: usize,
        dirty: bool,
    };

    pub fn beforeInput(self: *const Session) PendingInput {
        return .{ .count = self.entries.items.len, .dirty = self.dirty };
    }

    /// Only the explicitly admitted SDK starting block uses this mark.
    pub const PendingStartingInput = struct {
        owner: *const Session,
        prior_tip: ?usize,
        next_seq: u64,
        pending: PendingInput,
        usage: live_usage.Ledger.StartingInputMark,
    };

    pub fn beforeStartingInput(self: *const Session) !PendingStartingInput {
        return .{
            .owner = self,
            .prior_tip = try self.originalActiveOrdinal(),
            .next_seq = self.next_seq,
            .pending = self.beforeInput(),
            .usage = self.original_usage.beforeStartingInput(),
        };
    }

    /// The receipt names only the user and typed custom entries just
    /// appended by this one run. Never discard an assistant, tool, other
    /// input or noncontiguous ancestry, even on unexpected failure.
    pub fn discardRejectedStartingInput(self: *Session, mark: PendingStartingInput, ids: []const []const u8) bool {
        const first = mark.pending.count;
        if (mark.owner != self or first > self.entries.items.len or ids.len > 9) return false;
        const suffix = self.entries.items[first..];
        if (suffix.len != ids.len or self.next_seq != mark.next_seq +| @as(u64, @intCast(ids.len)) or
            !self.original_usage.canDiscardStartingInput(mark.usage)) return false;
        if (suffix.len == 0) return true;
        if (mark.prior_tip) |ordinal| {
            if (ordinal >= first) return false;
            const prior = suffix[0].parent_id orelse return false;
            if (!std.mem.eql(u8, prior, self.entries.items[ordinal].id)) return false;
        } else if (suffix[0].parent_id != null) return false;
        const tip = self.lastEntryId() orelse return false;
        if (!std.mem.eql(u8, tip, suffix[suffix.len - 1].id)) return false;
        for (suffix, ids, 0..) |row, id, i| {
            if (row.kind != .message or !std.mem.eql(u8, row.id, id)) return false;
            if (i == 0) {
                if (!std.mem.eql(u8, row.role, "user")) return false;
            } else {
                if (!std.mem.eql(u8, row.role, "custom") or row.custom_type == null) return false;
                const parent = row.parent_id orelse return false;
                if (!std.mem.eql(u8, parent, suffix[i - 1].id)) return false;
            }
        }
        if (self.tip_id) |id| self.gpa.free(id);
        self.tip_id = suffix[0].parent_id;
        suffix[0].parent_id = null;
        self.original_usage.discardStartingInput(first, self.entries.items.len, mark.usage);
        for (suffix) |*row| {
            const removed = self.index.remove(row.id);
            std.debug.assert(removed);
            row.deinit(self.gpa);
        }
        self.entries.shrinkRetainingCapacity(first);
        self.dirty = mark.pending.dirty;
        // Like legacy input rollback, never reuse IDs exposed to listeners.
        return true;
    }

    pub const QueuedInputRow = struct {
        id: []const u8,
        custom: bool,
    };

    /// Exact, run-owned mixed follow-up suffix only. Neither a completed
    /// response nor a tool checkpoint may be removed. The old starting and
    /// ordinary all-user rollback rules remain distinct.
    pub fn discardRejectedQueuedInput(self: *Session, mark: PendingStartingInput, rows: []const QueuedInputRow) bool {
        const first = mark.pending.count;
        if (mark.owner != self or first > self.entries.items.len or rows.len > 64) return false;
        const suffix = self.entries.items[first..];
        if (suffix.len != rows.len or self.next_seq != mark.next_seq +| @as(u64, @intCast(rows.len)) or
            !self.original_usage.canDiscardStartingInput(mark.usage)) return false;
        if (suffix.len == 0) return true;
        if (mark.prior_tip) |ordinal| {
            if (ordinal >= first) return false;
            const prior = suffix[0].parent_id orelse return false;
            if (!std.mem.eql(u8, prior, self.entries.items[ordinal].id)) return false;
        } else if (suffix[0].parent_id != null) return false;
        const tip = self.lastEntryId() orelse return false;
        if (!std.mem.eql(u8, tip, suffix[suffix.len - 1].id)) return false;
        for (suffix, rows, 0..) |row, claimed, i| {
            if (row.kind != .message or !std.mem.eql(u8, row.id, claimed.id)) return false;
            if (claimed.custom) {
                if (!std.mem.eql(u8, row.role, "custom") or row.custom_type == null) return false;
            } else if (!std.mem.eql(u8, row.role, "user")) return false;
            if (i != 0) {
                const parent = row.parent_id orelse return false;
                if (!std.mem.eql(u8, parent, suffix[i - 1].id)) return false;
            }
        }
        if (self.tip_id) |id| self.gpa.free(id);
        self.tip_id = suffix[0].parent_id;
        suffix[0].parent_id = null;
        self.original_usage.discardStartingInput(first, self.entries.items.len, mark.usage);
        for (suffix) |*row| {
            const removed = self.index.remove(row.id);
            std.debug.assert(removed);
            row.deinit(self.gpa);
        }
        self.entries.shrinkRetainingCapacity(first);
        self.dirty = mark.pending.dirty;
        return true;
    }

    /// A provider failure must not silently resend an unaccepted prompt
    /// on the next turn. Only remove an all-user suffix. Never erase a
    /// completed model response, a tool call or its result.
    pub fn discardRejectedInput(self: *Session, mark: PendingInput) void {
        if (mark.count >= self.entries.items.len) return;
        const suffix = self.entries.items[mark.count..];
        for (suffix) |e| if (e.kind != .message or !std.mem.eql(u8, e.role, "user")) return;
        if (self.tip_id) |id| self.gpa.free(id);
        // Take the original active leaf from the first discarded message;
        // it need not be the last entry on a branched timeline.
        self.tip_id = suffix[0].parent_id;
        suffix[0].parent_id = null;
        const restored = self.originalActiveOrdinal() catch blk: {
            self.original_usage.clearSelected();
            break :blk null;
        };
        self.original_usage.discardUsers(mark.count, self.entries.items.len, restored);
        for (suffix) |*e| {
            const removed = self.index.remove(e.id);
            std.debug.assert(removed);
            e.deinit(self.gpa);
        }
        self.entries.shrinkRetainingCapacity(mark.count);
        self.dirty = mark.dirty;
        // A streaming client may already have seen temporary IDs. Do not
        // hand them back out within the same process.
    }

    /// An explicitly selected empty root is different from the latest
    /// stored message. Legacy headers are resolved once, during parsing.
    pub fn lastEntryId(self: *const Session) ?[]const u8 {
        return self.tip_id;
    }

    /// Borrowed until the next mutation. A cursor advances in file order,
    /// not along the active branch. No copying or scanning of the prefix.
    pub fn entriesAfter(self: *const Session, since: ?[]const u8) ![]const SessionEntry {
        const i = if (since) |id| (self.index.get(id) orelse return error.UnknownEntry) + 1 else 0;
        return self.entries.items[i..];
    }

    /// Entries on the active branch (from root to tip).
    pub fn branchEntries(self: *const Session, gpa: std.mem.Allocator) ![]const *const SessionEntry {
        return self.branchEntriesAt(gpa, null);
    }

    /// Count exactly the ancestry walked by branchEntriesAt, without
    /// allocating a second array for callers that only need a count.
    pub fn branchEntryCountAt(self: *const Session, from: ?[]const u8) !usize {
        if (from) |id| if (!self.index.contains(id)) return error.UnknownEntry;
        var current: ?[]const u8 = if (from) |id| id else self.lastEntryId();
        var count: usize = 0;
        while (current) |id| {
            const item = self.entry(id) orelse return error.InvalidSession;
            if (count >= self.entries.items.len) return error.InvalidSession;
            count += 1;
            current = item.parent_id;
        }
        return count;
    }

    /// Caller owns the list, not the referenced entries. Selecting an
    /// inactive ancestor is a read and must not move the session tip.
    pub fn branchEntriesAt(self: *const Session, gpa: std.mem.Allocator, from: ?[]const u8) ![]const *const SessionEntry {
        if (from) |id| if (!self.index.contains(id)) return error.UnknownEntry;
        const tip = from orelse self.lastEntryId() orelse return try gpa.alloc(*const SessionEntry, 0);
        var chain: std.ArrayList(*const SessionEntry) = .empty;
        errdefer chain.deinit(gpa);

        var current: ?[]const u8 = tip;
        while (current) |cid| {
            const e = self.entry(cid) orelse return error.InvalidSession;
            if (chain.items.len >= self.entries.items.len) return error.InvalidSession;
            try chain.append(gpa, e);
            current = e.parent_id;
        }
        std.mem.reverse(*const SessionEntry, chain.items);
        return try chain.toOwnedSlice(gpa);
    }

    pub fn toJsonl(self: *const Session, gpa: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);

        {
            var line: std.Io.Writer.Allocating = .init(gpa);
            defer line.deinit();
            try line.writer.writeAll("{\"type\":\"header\",\"id\":");
            try std.json.Stringify.value(self.id, .{}, &line.writer);
            try line.writer.writeAll(",\"cwd\":");
            try std.json.Stringify.value(self.cwd, .{}, &line.writer);
            try line.writer.writeAll(",\"name\":");
            try std.json.Stringify.value(self.name, .{}, &line.writer);
            if (self.parent_session) |path| {
                try line.writer.writeAll(",\"parentSession\":");
                try std.json.Stringify.value(path, .{}, &line.writer);
            }
            try line.writer.writeAll(",\"next_seq\":");
            try line.writer.print("{d}", .{self.next_seq});
            if (self.tip_id) |t| {
                try line.writer.writeAll(",\"tipId\":");
                try std.json.Stringify.value(t, .{}, &line.writer);
            } else if (self.entries.items.len != 0) {
                // Older readers reject a non-string rather than silently
                // sending a previously abandoned conversation to a model.
                try line.writer.writeAll(",\"tipId\":{\"emptyRoot\":true}");
            }
            try line.writer.writeAll("}");
            try out.appendSlice(gpa, line.written());
            try out.append(gpa, '\n');
        }

        for (self.entries.items) |e| {
            var line: std.Io.Writer.Allocating = .init(gpa);
            defer line.deinit();
            try line.writer.writeAll("{\"type\":\"message\",\"id\":");
            try std.json.Stringify.value(e.id, .{}, &line.writer);
            try line.writer.writeAll(",\"parentId\":");
            if (e.parent_id) |p| {
                try std.json.Stringify.value(p, .{}, &line.writer);
            } else {
                try line.writer.writeAll("null");
            }
            try line.writer.writeAll(",\"role\":");
            try std.json.Stringify.value(e.role, .{}, &line.writer);
            if (std.mem.eql(u8, e.role, "custom")) {
                try line.writer.print(",\"display\":{}", .{e.display});
                if (e.custom_type) |value| {
                    try line.writer.writeAll(",\"customType\":");
                    try std.json.Stringify.value(value, .{}, &line.writer);
                }
            }
            try line.writer.writeAll(",\"content\":");
            try std.json.Stringify.value(e.content, .{}, &line.writer);
            if (e.kind != .message) try line.writer.print(",\"piZigEntryKind\":\"{s}\"", .{@tagName(e.kind)});
            if (e.timestamp_ms) |stamp| try line.writer.print(",\"timestamp\":{d}", .{stamp});
            if (e.stop_reason) |reason| try line.writer.print(",\"stopReason\":\"{s}\"", .{@tagName(reason)});
            if (e.duration_ms) |ms| {
                try line.writer.writeAll(",\"durationMs\":");
                try std.json.Stringify.value(ms, .{}, &line.writer);
            }
            if (e.source_stamp) |stamp| try line.writer.print(",\"piZigEntryTimestamp\":\"{s}\"", .{stamp});
            if (e.label) |label| {
                try line.writer.writeAll(",\"piZigLabel\":");
                try std.json.Stringify.value(label, .{}, &line.writer);
                if (e.label_stamp) |stamp| try line.writer.print(",\"piZigLabelTimestamp\":\"{s}\"", .{stamp});
            }
            inline for (.{ "api", "provider", "model" }) |key| {
                if (@field(e, key)) |value| {
                    try line.writer.writeAll(",\"" ++ key ++ "\":");
                    try std.json.Stringify.value(value, .{}, &line.writer);
                }
            }
            if (e.context_reset) try line.writer.writeAll(",\"piZigContextReset\":true");
            if (e.usage) |usage| {
                try line.writer.writeAll(",\"usage\":");
                try std.json.Stringify.value(usage, .{ .emit_null_optional_fields = false }, &line.writer);
            }
            if (e.tool_name) |name| {
                try line.writer.writeAll(",\"toolName\":");
                try std.json.Stringify.value(name, .{}, &line.writer);
            }
            if (e.is_error) try line.writer.writeAll(",\"isError\":true");
            if (e.tool_call_id) |tid| {
                try line.writer.writeAll(",\"toolCallId\":");
                try std.json.Stringify.value(tid, .{}, &line.writer);
            }
            if (e.tool_calls_json) |tcj| {
                try line.writer.writeAll(",\"toolCalls\":");
                try line.writer.writeAll(tcj);
            }
            try line.writer.writeAll("}");
            try out.appendSlice(gpa, line.written());
            try out.append(gpa, '\n');
        }

        return try out.toOwnedSlice(gpa);
    }

    pub fn save(self: *const Session, io: Io, path: []const u8) !void {
        _ = try self.write(io, path, true);
    }

    /// A native backup retains every persisted branch, not just the active
    /// context. Never replace an existing file, including a live session.
    pub fn backup(self: *const Session, io: Io, path: []const u8) !void {
        if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null or !std.ascii.endsWithIgnoreCase(path, ".jsonl")) return error.ExpectedJsonlPath;
        _ = try self.write(io, path, false);
    }

    fn digest(data: []const u8) [32]u8 {
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(data, &hash, .{});
        return hash;
    }

    fn write(self: *const Session, io: Io, path: []const u8, replace: bool) ![32]u8 {
        if (self.foreign_source) return error.ReadOnlyImport;
        const data = try self.toJsonl(self.gpa);
        defer self.gpa.free(data);
        if (data.len > max_session_bytes) return error.SessionTooLarge;
        var file = try Io.Dir.cwd().createFileAtomic(io, path, .{
            .make_path = true,
            .replace = replace,
            .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600),
        });
        defer file.deinit(io);
        try file.file.writePositionalAll(io, data, 0);
        try file.file.sync(io);
        if (replace) try file.replace(io) else try file.link(io);
        return digest(data);
    }

    pub const max_session_bytes = 32 * 1024 * 1024;

    // Zig 0.16 returns StreamTooLong when the limit is *reached*. A
    // successful save at exactly 32 MiB must still be readable by resume,
    // change detection, discovery, usage inspection and archive conversion.
    fn readBytes(gpa: std.mem.Allocator, io: Io, path: []const u8) ![]u8 {
        return Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_session_bytes + 1)) catch |err| switch (err) {
            error.StreamTooLong => error.SessionTooLarge,
            else => err,
        };
    }

    pub fn load(gpa: std.mem.Allocator, io: Io, path: []const u8) !Session {
        return loadAt(gpa, io, path, null);
    }

    pub fn loadAt(gpa: std.mem.Allocator, io: Io, path: []const u8, leaf: ?[]const u8) !Session {
        const raw = try readBytes(gpa, io, path);
        defer gpa.free(raw);
        var loaded = try parseAt(gpa, raw, leaf, false);
        loaded.saved_hash = digest(raw);
        return loaded;
    }

    pub fn parseJsonl(gpa: std.mem.Allocator, raw: []const u8) !Session {
        return parseJsonlAt(gpa, raw, null);
    }

    /// The ordinary file-backed projection, applied to an owned caller
    /// buffer without setting a persisted-source hash or any path.
    pub fn parseJsonlAt(gpa: std.mem.Allocator, raw: []const u8, leaf: ?[]const u8) !Session {
        if (raw.len > max_session_bytes) return error.SessionTooLarge;
        return parseAt(gpa, raw, leaf, false);
    }

    /// A caller must explicitly opt into inactive history. Never infer a
    /// path or permissions from archive metadata.
    pub const ArchiveView = union(enum) {
        active,
        leaf: []const u8,
        tree,
    };

    pub fn parseArchive(gpa: std.mem.Allocator, raw: []const u8, view: ArchiveView) !Session {
        return parseArchiveForUse(gpa, raw, view, .ordinary);
    }

    fn parseArchiveForUse(gpa: std.mem.Allocator, raw: []const u8, view: ArchiveView, tree_use: ArchiveTreeUse) !Session {
        if (raw.len > max_session_bytes) return error.SessionTooLarge;
        var loaded = try parseAtWithTreeUse(gpa, raw, if (view == .leaf) view.leaf else null, view == .tree, tree_use);
        if (view == .active and !loaded.foreign_source) {
            // Ordinary native loading preserves all siblings; archive
            // exchange defaults to a projected ancestry instead.
            defer loaded.deinit();
            var active = try loaded.forkThrough(gpa, loaded.id, loaded.lastEntryId());
            active.foreign_source = true;
            active.dirty = false;
            return active;
        }
        loaded.foreign_source = true;
        return loaded;
    }

    /// Explicit conversion only. Unlike regular session loading, this reads
    /// all branches of a Pi archive. Never use it for automatic resume.
    pub fn loadTree(gpa: std.mem.Allocator, io: Io, path: []const u8) !Session {
        const raw = try readBytes(gpa, io, path);
        defer gpa.free(raw);
        return parseAt(gpa, raw, null, true);
    }

    const ArchiveTreeUse = enum { ordinary, inspection };

    fn parseAt(gpa: std.mem.Allocator, raw: []const u8, leaf: ?[]const u8, tree: bool) !Session {
        return parseAtWithTreeUse(gpa, raw, leaf, tree, .ordinary);
    }

    fn parseAtWithTreeUse(gpa: std.mem.Allocator, raw: []const u8, leaf: ?[]const u8, tree: bool, tree_use: ArchiveTreeUse) !Session {
        var session: ?Session = null;
        var empty_root = false;
        errdefer if (session) |*s| s.deinit();

        var it = std.mem.splitScalar(u8, raw, '\n');
        while (it.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            try @import("../ai/wire.zig").checkJson(gpa, line);
            var parsed = try std.json.parseFromSlice(std.json.Value, gpa, line, .{});
            defer parsed.deinit();
            if (parsed.value != .object) return error.InvalidSession;
            const obj = parsed.value.object;
            const typ = try string(obj, "type");
            const id = try string(obj, "id");
            if (id.len == 0) return error.InvalidSession;
            if (session == null and std.mem.eql(u8, typ, "session")) {
                const pi = @import("pi_session.zig");
                if (tree_use == .inspection) {
                    return if (tree) pi.projectTreeForInspection(gpa, raw) else pi.projectAtForTranscriptInspection(gpa, raw, leaf);
                }
                return if (tree) pi.projectTree(gpa, raw) else pi.projectAt(gpa, raw, leaf);
            }
            if (std.mem.eql(u8, typ, "header")) {
                if (session != null) return error.InvalidSession;
                session = try Session.init(gpa, id, try string(obj, "cwd"));
                const s = &session.?;
                if (try optionalString(obj, "name")) |name| try s.setName(name);
                if (try optionalString(obj, "parentSession")) |parent| try s.setParent(parent);
                if (obj.get("next_seq")) |ns| {
                    if (ns != .integer or ns.integer < 1) return error.InvalidSession;
                    s.next_seq = @intCast(ns.integer);
                }
                switch (try nativeTip(obj)) {
                    .empty_root => empty_root = true,
                    .entry => |tip| s.tip_id = try gpa.dupe(u8, tip),
                    .latest => {},
                }
            } else if (std.mem.eql(u8, typ, "message")) {
                if (session == null) return error.InvalidSession;
                const s = &session.?;
                const calls_json = if (obj.get("toolCalls")) |tc| blk: {
                    if (tc != .array) return error.InvalidSession;
                    break :blk try std.json.Stringify.valueAlloc(gpa, tc, .{});
                } else null;
                defer if (calls_json) |t| gpa.free(t);
                const kind = if (try optionalString(obj, "piZigEntryKind")) |k|
                    std.meta.stringToEnum(EntryKind, k) orelse return error.InvalidSession
                else
                    .message;
                if (kind != .message and obj.contains("usage")) return error.InvalidSession;
                if (kind == .summary and !std.mem.eql(u8, try string(obj, "role"), "user")) return error.InvalidSession;
                try s.addEntry(.{
                    .kind = kind,
                    .label = try optionalString(obj, "piZigLabel"),
                    .label_stamp = isoTimestamp(try optionalString(obj, "piZigLabelTimestamp")),
                    .source_stamp = isoTimestamp(try optionalString(obj, "piZigEntryTimestamp")),
                    .id = id,
                    .parent_id = try optionalString(obj, "parentId"),
                    .role = try string(obj, "role"),
                    .custom_type = try optionalString(obj, "customType"),
                    .display = if (obj.get("display")) |v| if (v == .bool) v.bool else return error.InvalidSession else false,
                    .content = try string(obj, "content"),
                    .tool_call_id = try optionalString(obj, "toolCallId"),
                    .tool_name = try optionalString(obj, "toolName"),
                    .is_error = if (obj.get("isError")) |v| if (v == .bool) v.bool else return error.InvalidSession else false,
                    .usage = Usage.parse(obj.get("usage"), .pi),
                    .context_reset = if (obj.get("piZigContextReset")) |v| if (v == .bool) v.bool else return error.InvalidSession else false,
                    .api = try optionalString(obj, "api"),
                    .provider = try optionalString(obj, "provider"),
                    .model = try optionalString(obj, "model"),
                    .stop_reason = if (try optionalString(obj, "stopReason")) |r| try StopReason.parse(r) else null,
                    .duration_ms = try durationMs(obj.get("durationMs")),
                    .timestamp_ms = if (obj.get("timestamp")) |v| if (v == .integer) v.integer else return error.InvalidSession else null,
                    .tool_calls_json = calls_json,
                });
                s.next_seq = try nextAfter(s.next_seq, id);
            } else return error.UnsupportedSession;
        }
        if (session == null) return error.InvalidSession;
        const s = &session.?;
        if (s.tip_id) |tip| {
            if (!s.index.contains(tip)) return error.InvalidSession;
        } else if (!empty_root and s.entries.items.len != 0) {
            try s.setTip(s.entries.items[s.entries.items.len - 1].id);
        }
        s.noteMissingOriginalHistory();
        if (leaf) |id| {
            // Even a native source is read-only when an explicit ancestry
            // is requested: never replace its other branches with this view.
            var view = try s.forkThrough(gpa, s.id, id);
            view.foreign_source = true;
            view.dirty = false;
            s.deinit();
            return view;
        }
        s.dirty = false;
        return s.*;
    }

    /// A clone preserves other branches and the selected tip.
    pub fn fork(self: *const Session, gpa: std.mem.Allocator, new_id: []const u8) !Session {
        var s = try Session.init(gpa, new_id, self.cwd);
        errdefer s.deinit();
        try s.setName(self.name);
        if (self.parent_session) |path| try s.setParent(path);
        s.next_seq = self.next_seq;
        for (self.entries.items) |e| try s.addEntry(e);
        if (self.tip_id) |t| try s.setTip(t);
        s.original_usage = try self.original_usage.copied(gpa);
        return s;
    }

    const ForkView = union(enum) {
        explicit: ?[]const u8,
        active,
    };

    /// Copy only the specified ancestry (null is a new root).
    pub fn forkThrough(self: *const Session, gpa: std.mem.Allocator, new_id: []const u8, tip: ?[]const u8) !Session {
        return self.forkOwnedAncestry(gpa, new_id, .{ .explicit = tip });
    }

    fn forkOwnedAncestry(self: *const Session, gpa: std.mem.Allocator, new_id: []const u8, view: ForkView) !Session {
        const tip = switch (view) {
            .explicit => |id| id,
            .active => self.lastEntryId(),
        };
        var s = try Session.init(gpa, new_id, self.cwd);
        errdefer s.deinit();
        try s.setName(self.name);
        if (self.parent_session) |path| try s.setParent(path);
        s.next_seq = self.next_seq;
        var chain: std.ArrayList(*const SessionEntry) = .empty;
        defer chain.deinit(gpa);
        var current = tip;
        while (current) |id| {
            const e = self.entry(id) orelse return error.UnknownEntry;
            try chain.append(gpa, e);
            current = e.parent_id;
        }
        var i = chain.items.len;
        while (i > 0) {
            i -= 1;
            var item = chain.items[i].*;
            // forkThrough does not copy the original, inactive branch. Count
            // retained messages once, without inventing missing usage.
            if (item.kind == .replay) item.kind = .message;
            try s.addEntry(item);
        }
        if (tip) |t| {
            try s.setTip(t);
            self.transferForkOriginalUsage(&s, chain.items, t, view == .active) catch |err| switch (err) {
                error.UnprovenOriginalAncestry => s.noteMissingOriginalHistory(),
                error.OutOfMemory, error.InvalidSession => return err,
            };
        }
        return s;
    }

    fn transferForkOriginalUsage(self: *const Session, result: *Session, newest_first: []const *const SessionEntry, tip: []const u8, preserve_active: bool) !void {
        if (newest_first.len == 0 or result.entries.items.len != newest_first.len) return error.InvalidSession;
        const exact = try self.originalCursor(tip);
        if (!exact.complete) return error.UnprovenOriginalAncestry;
        const selected = if (preserve_active) try self.originalActiveCursor() else exact;
        var prefix = try self.original_usage.copySelectedPrefix(result.gpa, selected, newest_first.len);
        defer prefix.deinit(result.gpa);
        const remapped_exact = prefix.remap(exact) orelse return error.UnprovenOriginalAncestry;
        const remapped_selected = prefix.remap(selected) orelse return error.UnprovenOriginalAncestry;

        var previous: ?usize = null;
        var cursor: OriginalUsageCursor = .{ .complete = !self.original_usage.detached };
        for (0..newest_first.len) |ordinal| {
            const row = newest_first[newest_first.len - 1 - ordinal];
            const at = self.index.get(row.id) orelse return error.InvalidSession;
            if (at >= self.entries.items.len or &self.entries.items[at] != row) return error.InvalidSession;
            const parent: ?usize = if (row.parent_id) |id|
                self.index.get(id) orelse return error.InvalidSession
            else
                null;
            if (parent != previous or (parent != null and parent.? >= at) or
                !std.mem.eql(u8, result.entries.items[ordinal].id, row.id)) return error.InvalidSession;
            previous = at;
            if (self.original_usage.at(at)) |bound| {
                cursor = bound;
            } else if (self.original_usage.isUnbound(at)) {
                cursor = .{ .complete = false };
            } else if (row.kind != .message or originalCandidate(row) != null) {
                cursor.complete = false;
            }
            prefix.bindAnchor(ordinal, cursor);
        }
        const last = newest_first.len - 1;
        const child_tip = prefix.owned.at(last) orelse return error.InvalidSession;
        if (child_tip.tail != remapped_exact.tail or child_tip.complete != remapped_exact.complete)
            return error.UnprovenOriginalAncestry;
        if (remapped_selected.tail != child_tip.tail or remapped_selected.complete != child_tip.complete)
            prefix.owned.retainSelected(last, remapped_selected);
        result.original_usage = prefix.takeLedger();
    }

    pub const Stats = struct {
        sessionId: []const u8,
        sessionFile: ?[]const u8,
        userMessages: usize = 0,
        assistantMessages: usize = 0,
        toolCalls: usize = 0,
        toolResults: usize = 0,
        totalMessages: usize = 0,
        activeContextEntries: usize = 0,
        projectionEntries: usize = 0,
        tokens: accounting.Tokens = .{},
        contextUsage: ?@import("budget.zig").ContextUsage = null,
        usageRecords: usize = 0,
        toolUsageRecords: usize = 0,
        usageComplete: bool = false,
        cost: std.json.Value = .null,
        costRecords: usize = 0,
        providerBilledRecords: usize = 0,
        costBasis: accounting.Basis = .unknown,
    };

    /// Counts the whole original session tree, not just the current branch.
    /// Context copies, summaries and incomplete pricing must not look like
    /// additional billable completions or a zero-cost provider.
    pub fn stats(self: *const Session, path: ?[]const u8) !Stats {
        var result: Stats = .{ .sessionId = self.id, .sessionFile = path };
        var tip = self.lastEntryId();
        while (tip) |id| {
            result.activeContextEntries += 1;
            tip = (self.entry(id) orelse return error.InvalidSession).parent_id;
        }
        var totals: accounting.Totals = .{};
        for (self.entries.items) |e| {
            if (e.kind != .message) {
                result.projectionEntries += 1;
                continue;
            }
            result.totalMessages += 1;
            const assistant = std.mem.eql(u8, e.role, "assistant");
            if (assistant) result.assistantMessages += 1;
            if (std.mem.eql(u8, e.role, "user")) result.userMessages += 1;
            if (std.mem.eql(u8, e.role, "tool")) result.toolResults += 1;
            if (e.tool_calls_json) |raw| {
                const list = try std.json.parseFromSlice(std.json.Value, self.gpa, raw, .{});
                defer list.deinit();
                if (list.value != .array) return error.InvalidToolCalls;
                result.toolCalls += list.value.array.items.len;
            }
            if (e.usageSource()) |source| {
                if (source == .toolResult) {
                    result.toolUsageRecords += 1;
                } else if (e.usage != null) result.usageRecords += 1;
                totals.add(e.usage);
            }
        }
        totals.finish();
        result.usageComplete = totals.usageComplete;
        result.tokens = totals.tokens;
        result.cost = totals.cost;
        result.costRecords = totals.costRecords;
        result.providerBilledRecords = totals.providerBilledRecords;
        result.costBasis = totals.costBasis;
        return result;
    }

    /// Lightweight footer accounting. Do not parse arbitrary historical
    /// tool arguments on every redraw or count replay copies as calls.
    pub fn usageTotals(self: *const Session) accounting.Totals {
        var totals: accounting.Totals = .{};
        for (self.entries.items) |*e| {
            if (e.usageSource() != null) totals.add(e.usage);
        }
        totals.finish();
        return totals;
    }

    /// Bounded numeric evidence over exactly the original rows already used
    /// by native accounting. No content, storage, model identity, or cost.
    pub fn usageEvidence(self: *const Session) !usage_evidence.Recorded {
        return projectUsageEvidence(self.entries.items);
    }

    fn projectUsageEvidence(entries: []const SessionEntry) !usage_evidence.Recorded {
        if (entries.len > usage_evidence.max_entries) return error.UsageEvidenceTooManyEntries;
        var result: usage_evidence.Builder = .{};
        for (entries) |*usage_row| {
            if (usage_row.usageSource() != null) try result.add(usage_row.usage);
        }
        return result.finish();
    }

    /// Numeric usage evidence on the current stored ancestry only. An
    /// explicitly empty root stays empty; detached originals are not
    /// recovered from a compaction's summary or replay copies.
    pub fn activeUsageEvidence(self: *const Session) !usage_evidence.Recorded {
        return self.projectUsageAncestry(self.lastEntryId());
    }

    pub const UsageBranchAnchor = union(enum) {
        empty_root,
        entry: []const u8,
    };

    pub fn branchUsageEvidence(self: *const Session, anchor: UsageBranchAnchor) !usage_evidence.Recorded {
        return self.projectUsageAncestry(try self.usageBranchStart(anchor));
    }

    fn usageBranchStart(self: *const Session, anchor: UsageBranchAnchor) !?[]const u8 {
        const selected: ?[]const u8 = switch (anchor) {
            .empty_root => null,
            .entry => |id| blk: {
                if (id.len == 0 or !self.index.contains(id)) return error.UnknownEntry;
                break :blk id;
            },
        };
        return selected;
    }

    const UsageAncestry = struct {
        session: *const Session,
        upper_bound: usize,
        current_id: ?[]const u8,

        fn next(self: *UsageAncestry) !?*const SessionEntry {
            const id = self.current_id orelse return null;
            const position = self.session.index.get(id) orelse return error.InvalidSession;
            // addEntry writes parents first. Require that invariant before
            // indexing, so a corrupt link cannot loop or count a row twice.
            if (position >= self.upper_bound) return error.InvalidSession;
            const usage_row = &self.session.entries.items[position];
            if (!std.mem.eql(u8, usage_row.id, id)) return error.InvalidSession;
            self.upper_bound = position;
            self.current_id = usage_row.parent_id;
            return usage_row;
        }
    };

    fn usageAncestry(self: *const Session, start: ?[]const u8) !UsageAncestry {
        if (start != null and self.entries.items.len > usage_evidence.max_entries) return error.UsageEvidenceTooManyEntries;
        return .{ .session = self, .upper_bound = self.entries.items.len, .current_id = start };
    }

    fn projectUsageAncestry(self: *const Session, start: ?[]const u8) !usage_evidence.Recorded {
        var evidence: usage_evidence.Builder = .{};
        var entries = try self.usageAncestry(start);
        while (try entries.next()) |row| {
            if (row.usageSource() != null) try evidence.add(row.usage);
        }
        return evidence.finish();
    }

    pub const OriginalUsageEvidence = live_usage.Report;
    pub const OriginalUsageReceiptKind = live_usage.ReceiptKind;
    pub const OriginalUsageReconciliation = live_usage.Reconciliation;
    pub const OriginalUsageCursor = live_usage.Cursor;
    pub const max_original_import_rows = usage_evidence.max_entries;

    fn originalCandidate(row: *const SessionEntry) ?accounting.Source {
        return if (row.terminalDiagnostic()) null else row.usageSource();
    }

    /// Traverse only as much legacy physical ancestry as needed to find
    /// an exact saved in-memory frontier. No receipts are inferred here.
    fn originalCursor(self: *const Session, start: ?[]const u8) !live_usage.Cursor {
        var id = start;
        var before = self.entries.items.len;
        var complete = true;
        for (0..live_usage.Ledger.max_anchors) |_| {
            const key = id orelse return .{ .complete = complete and (start == null or !self.original_usage.detached) };
            const at = self.index.get(key) orelse return error.InvalidSession;
            if (at >= before) return error.InvalidSession;
            const row = &self.entries.items[at];
            if (!std.mem.eql(u8, row.id, key)) return error.InvalidSession;
            if (self.original_usage.at(at)) |bound| {
                return .{ .tail = bound.tail, .complete = complete and bound.complete };
            }
            if (self.original_usage.isUnbound(at)) return .{ .complete = false };
            if (row.kind != .message or originalCandidate(row) != null) complete = false;
            before = at;
            id = row.parent_id;
        }
        return .{ .complete = id == null and complete and (start == null or !self.original_usage.detached) };
    }

    fn originalActiveOrdinal(self: *const Session) !?usize {
        const tip = self.lastEntryId() orelse return null;
        const at = self.index.get(tip) orelse return error.InvalidSession;
        if (at >= self.entries.items.len or !std.mem.eql(u8, self.entries.items[at].id, tip))
            return error.InvalidSession;
        return at;
    }

    pub fn originalActiveCursor(self: *const Session) !OriginalUsageCursor {
        return self.original_usage.selectedAt(try self.originalActiveOrdinal()) orelse
            try self.originalCursor(self.lastEntryId());
    }

    pub fn retainOriginalActiveCursor(self: *Session, cursor: OriginalUsageCursor) void {
        const at = self.originalActiveOrdinal() catch {
            self.original_usage.clearSelected();
            return;
        };
        const exact = self.originalCursor(self.lastEntryId()) catch live_usage.Cursor{ .complete = false };
        if (exact.tail == cursor.tail and exact.complete == cursor.complete) {
            self.original_usage.clearSelected();
        } else {
            self.original_usage.retainSelected(at, cursor);
        }
    }

    fn continuationSelection(self: *const Session, parent: ?[]const u8) ?OriginalUsageCursor {
        const active = self.lastEntryId() orelse return if (parent == null) self.original_usage.selectedAt(null) else null;
        const parent_id = parent orelse return null;
        if (!std.mem.eql(u8, parent_id, active)) return null;
        const tip = self.originalActiveOrdinal() catch return null;
        return self.original_usage.selectedAt(tip);
    }

    const OriginalAppend = struct {
        prior: ?OriginalUsageCursor = null,
        receipt: ?accounting.OwnedUsageReceipt = null,
        adopted_selection: bool = false,
    };

    fn prepareOriginalAppend(self: *Session, row: *const SessionEntry) !OriginalAppend {
        const selected = self.continuationSelection(row.parent_id);
        const kind = originalCandidate(row);
        const fresh_root = row.kind == .message and row.parent_id == null and self.original_usage.detached;
        if (kind == null and selected == null and !fresh_root) return .{};

        const prior = selected orelse try self.originalCursor(row.parent_id);
        const receipt: ?accounting.OwnedUsageReceipt = if (kind) |source| .{
            .source = source,
            // A normalized response does not prove scalar-zero presence.
            .sample = if (row.usage) |u| usage_evidence.Original.fromUsage(u, .{}) else null,
        } else null;
        if (receipt != null) try self.original_usage.reserveReceipt(self.gpa);
        try self.original_usage.reserveAnchor(self.gpa, self.entries.items.len);
        return .{ .prior = prior, .receipt = receipt, .adopted_selection = selected != null };
    }

    fn commitOriginalAppend(self: *Session, ordinal: usize, planned: OriginalAppend) void {
        if (planned.prior) |prior| {
            const next = if (planned.receipt) |receipt| self.original_usage.appendReserved(prior, receipt) else prior;
            self.original_usage.bindReserved(ordinal, next);
        }
        const row = &self.entries.items[ordinal];
        const rejectable = row.kind == .message and std.mem.eql(u8, row.role, "user");
        self.original_usage.onAppend(ordinal, planned.adopted_selection, rejectable);
    }

    /// Internal projection step: the two anchors are siblings/copies of
    /// originals already present in the same staged tree, never file IDs.
    pub fn bindOriginalProjection(self: *Session, projected: []const u8, original: []const u8) !void {
        const at = self.index.get(projected) orelse return;
        const prior = self.index.get(original) orelse return;
        if (prior >= at or self.entries.items[at].kind == .message) return;
        const cursor = try self.originalCursor(original);
        try self.original_usage.bind(self.gpa, at, cursor);
    }

    /// Internal read-only Pi admission, while the selected raw row is still
    /// owned and before its accounting-only metadata is discarded.
    pub fn capturePiOriginal(self: *Session, prior: OriginalUsageCursor, row: std.json.Value, kind: []const u8) !OriginalUsageCursor {
        const admitted = accounting.piOriginalUsageReceipt(row, kind) catch |err| switch (err) {
            error.InvalidSession => return .{ .tail = prior.tail, .complete = false },
            else => return err,
        };
        return if (admitted) |receipt| try self.original_usage.append(self.gpa, prior, receipt) else prior;
    }

    pub fn bindPiOriginal(self: *Session, id: []const u8, cursor: OriginalUsageCursor) std.mem.Allocator.Error!void {
        const at = self.index.get(id) orelse return;
        try self.original_usage.bind(self.gpa, at, cursor);
    }

    pub fn noteMissingOriginalHistory(self: *Session) void {
        self.original_usage.detached = true;
        self.retainOriginalActiveCursor(.{ .complete = false });
    }

    pub fn originalActiveUsageEvidence(self: *const Session) !OriginalUsageEvidence {
        return self.original_usage.report(try self.originalActiveCursor());
    }

    /// Split the exact same original active frontier used by the old report.
    /// No history is reconstructed or read from persistent storage.
    pub fn reconcileOriginalActiveUsage(self: *const Session, kind: OriginalUsageReceiptKind) !OriginalUsageReconciliation {
        return self.original_usage.reconcile(try self.originalActiveCursor(), kind);
    }

    pub fn originalBranchUsageEvidence(self: *const Session, anchor: UsageBranchAnchor) !OriginalUsageEvidence {
        const start = try self.usageBranchStart(anchor);
        return self.original_usage.report(try self.originalCursor(start));
    }

    /// Split the same explicit frontier used by originalBranchUsageEvidence,
    /// not the potentially newer active-only cursor at the same physical tip.
    pub fn reconcileOriginalBranchUsage(self: *const Session, anchor: UsageBranchAnchor, kind: OriginalUsageReceiptKind) !OriginalUsageReconciliation {
        const start = try self.usageBranchStart(anchor);
        return self.original_usage.reconcile(try self.originalCursor(start), kind);
    }

    /// Group original receipts on an explicitly selected stored ancestry.
    pub fn branchModelStats(self: *const Session, a: std.mem.Allocator, anchor: UsageBranchAnchor) !accounting.Models {
        const AccountedRow = struct {
            entry: *const SessionEntry,
            source: accounting.Source,
        };
        var entries = try self.usageAncestry(try self.usageBranchStart(anchor));
        var newest_first: std.ArrayList(AccountedRow) = .empty;
        defer newest_first.deinit(a);
        while (try entries.next()) |row| {
            if (row.usageSource()) |source| try newest_first.append(a, .{ .entry = row, .source = source });
        }

        var builder = accounting.BranchModelBuilder.init(a);
        errdefer builder.deinit();
        var remaining = newest_first.items.len;
        while (remaining != 0) {
            remaining -= 1;
            const item = newest_first.items[remaining];
            const row = item.entry;
            try builder.add(item.source, row.usage, row.provider, row.api, row.model);
        }
        return builder.finish();
    }

    /// Same message scope as stats(), grouped only by identity explicitly
    /// recorded on each row. Tool traffic is not guessed from its parent.
    pub fn modelStats(self: *const Session, a: std.mem.Allocator) !accounting.Models {
        var builder = accounting.Builder.init(a);
        errdefer builder.memory.deinit();
        for (self.entries.items) |e| {
            const source = e.usageSource() orelse continue;
            try builder.add(source, e.usage, e.provider, e.api, e.model);
        }
        return builder.finish();
    }

    pub const ForkMessage = struct { entryId: []const u8, text: []const u8 };

    /// All branches, in file order, without projection copies or summaries.
    /// Free the array with the supplied allocator. Its strings are borrowed.
    pub fn forkMessages(self: *const Session, a: std.mem.Allocator) ![]ForkMessage {
        var entries: std.ArrayList(ForkMessage) = .empty;
        errdefer entries.deinit(a);
        for (self.entries.items) |e| {
            if (e.kind == .message and e.canForkBefore() and e.content.len > 0) {
                try entries.append(a, .{ .entryId = e.id, .text = e.content });
            }
        }
        return entries.toOwnedSlice(a);
    }

    pub fn lastAssistantText(self: *const Session) ?[]const u8 {
        return self.lastAssistantTextImpl(false);
    }

    /// The typed RPC contract is authored text, not display placeholders.
    pub fn lastAssistantRpcText(self: *const Session) ?[]const u8 {
        return self.lastAssistantTextImpl(true);
    }

    fn lastAssistantTextImpl(self: *const Session, comptime rpc: bool) ?[]const u8 {
        var current = self.lastEntryId();
        while (current) |id| {
            const e = self.entry(id) orelse return null;
            if (e.stopReason()) |reason| {
                const raw = if (rpc) e.projected_assistant_rpc_text orelse e.content else e.content;
                const text = @import("command_space.zig").trim(raw);
                if (text.len > 0) return text;
                // Do not present an older answer as the answer to a newer
                // successful turn that contained no visible text.
                if (reason == .stop and !e.is_error) return null;
            }
            current = e.parent_id;
        }
        return null;
    }

    /// Tree summary for /tree (caller frees).
    pub fn treeSummary(self: *const Session, gpa: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        const tip = self.lastEntryId();
        for (self.entries.items) |e| {
            const mark: []const u8 = if (tip != null and std.mem.eql(u8, e.id, tip.?)) " *" else "";
            const line = try std.fmt.allocPrint(gpa, "{s} <- {s} [{s}] {s}{s}{s}{s}\n", .{
                e.id,
                e.parent_id orelse "null",
                e.role,
                if (e.hiddenCustom()) "[hidden custom message]" else truncate(e.content, 40),
                if (e.label != null) " #" else "",
                e.label orelse "",
                mark,
            });
            defer gpa.free(line);
            try out.appendSlice(gpa, line);
        }
        return try out.toOwnedSlice(gpa);
    }
};

fn truncate(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    while (end > 0 and s[end] & 0xc0 == 0x80) end -= 1;
    return s[0..end];
}

fn string(obj: std.json.ObjectMap, key: []const u8) ![]const u8 {
    return try optionalString(obj, key) orelse error.InvalidSession;
}

const NativeTip = union(enum) { latest, empty_root, entry: []const u8 };

/// Missing or null means "last physical row" in older native saves.
/// Explicitly selecting the empty root must survive later reloads.
fn nativeTip(obj: std.json.ObjectMap) !NativeTip {
    const tip = obj.get("tipId") orelse return .latest;
    switch (tip) {
        .null => return .latest,
        .string => return .{ .entry = tip.string },
        .object => {
            const marker = tip.object.get("emptyRoot") orelse return error.InvalidSession;
            if (tip.object.count() != 1 or marker != .bool or !marker.bool) return error.InvalidSession;
            return .empty_root;
        },
        else => return error.InvalidSession,
    }
}

fn optionalString(obj: std.json.ObjectMap, key: []const u8) !?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => v.string,
        .null => null,
        else => error.InvalidSession,
    };
}

fn newer(_: void, a: SessionInfo, b: SessionInfo) bool {
    if (a.mtime_ns == b.mtime_ns) return std.mem.lessThan(u8, a.path, b.path);
    return a.mtime_ns > b.mtime_ns;
}

pub const Branch = struct { entryId: []const u8, active: bool, leaf: bool };

/// Explicit local inspection of native and Pi JSONL. Extract entry IDs only:
/// neither message bodies nor prior prompts, commands or tool data are printed.
/// The caller supplies a temporary arena to hold the index and its result.
pub fn listBranches(arena: std.mem.Allocator, io: Io, path: []const u8) ![]const Branch {
    return inspect(arena, try Session.readBytes(arena, io, path), .{});
}

pub const BranchList = struct {
    memory: std.heap.ArenaAllocator,
    entries: []const Branch,

    pub fn deinit(self: *BranchList) void {
        self.memory.deinit();
        self.* = undefined;
    }
};

/// Scan the parent graph from caller-owned bytes. Keep a private copy of
/// the IDs, never the input buffer or any message content.
pub fn jsonlBranches(gpa: std.mem.Allocator, raw: []const u8) !BranchList {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const entries = try inspect(arena.allocator(), raw, .{});
    return .{ .memory = arena, .entries = entries };
}

pub const SessionTree = @import("topology.zig").Tree;
pub const TreeEntry = @import("topology.zig").Row;

/// Inspect an archive in source order, before any import, replay, editing or
/// projection. This validates structural links, not the meaning of payloads.
/// The returned snapshot owns only IDs and topology. Call deinit.
pub fn jsonlTree(gpa: std.mem.Allocator, raw: []const u8) !SessionTree {
    var tree = SessionTree{ .memory = std.heap.ArenaAllocator.init(gpa) };
    errdefer tree.deinit();
    _ = try inspect(tree.memory.allocator(), raw, .{ .tree = &tree });
    return tree;
}

/// The raw structural view is separate from projected or writable history.
pub const ArchiveEntryStructure = struct {
    memory: std.heap.ArenaAllocator,
    rows: []const Row,

    pub const Scope = union(enum) {
        active,
        ancestry: []const u8,
    };

    pub const Kind = enum {
        message,
        thinking_level_change,
        model_change,
        usage,
        compaction,
        branch_summary,
        custom,
        custom_message,
        context_edit,
        label,
        session_info,
        other,
    };

    pub const Row = struct {
        entry_id: []const u8,
        parent_id: ?[]const u8,
        kind: Kind,
    };

    pub fn deinit(self: *ArchiveEntryStructure) void {
        self.memory.deinit();
        self.* = undefined;
    }
};

/// Inspect one raw ancestry, not a conversation projection. A missing explicit
/// ID returns null after structural validation; a valid empty root has no rows.
/// Only selected IDs, original parent links and fixed kind tags are copied out.
pub fn inspectJsonlEntryStructure(gpa: std.mem.Allocator, raw: []const u8, scope: ArchiveEntryStructure.Scope) !?ArchiveEntryStructure {
    var tree = SessionTree{ .memory = std.heap.ArenaAllocator.init(gpa) };
    defer tree.deinit();
    const staging_allocator = tree.memory.allocator();
    var kinds: std.ArrayList(ArchiveEntryStructure.Kind) = .empty;
    _ = try inspect(staging_allocator, raw, .{ .tree = &tree, .structure_kinds = &kinds });

    const indices = switch (scope) {
        .active => try tree.branchIndices(staging_allocator, null),
        .ancestry => |id| tree.branchIndices(staging_allocator, id) catch |err| switch (err) {
            error.UnknownEntry => return null,
            else => return err,
        },
    };
    var memory = std.heap.ArenaAllocator.init(gpa);
    errdefer memory.deinit();
    const result_allocator = memory.allocator();
    const rows = try result_allocator.alloc(ArchiveEntryStructure.Row, indices.len);
    // Ancestry is root-to-tip; every recorded parent is the preceding row.
    // Reuse its owned ID so no result slice remains in the temporary tree.
    var previous: ?[]const u8 = null;
    for (rows, indices) |*row, index| {
        const source = tree.entries[index];
        const entry_id = try result_allocator.dupe(u8, source.entryId);
        row.* = .{
            .entry_id = entry_id,
            .parent_id = if (source.parentId != null) previous.? else null,
            .kind = kinds.items[index],
        };
        previous = entry_id;
    }
    return .{ .memory = memory, .rows = rows };
}

pub fn fileTree(gpa: std.mem.Allocator, io: Io, path: []const u8) !SessionTree {
    const raw = try Session.readBytes(gpa, io, path);
    defer gpa.free(raw);
    return jsonlTree(gpa, raw);
}

/// Inspect the source in place, including every sibling, before any
/// compaction or edit projection strips historical billing information.
pub fn fileUsage(gpa: std.mem.Allocator, io: Io, path: []const u8) !accounting.File {
    return fileUsageAt(gpa, io, path, null);
}

/// Select a source ancestry by exact entry ID, or null for the whole file.
/// This follows recorded parent links before any context projection.
pub fn fileUsageAt(gpa: std.mem.Allocator, io: Io, path: []const u8, leaf: ?[]const u8) !accounting.File {
    const raw = try Session.readBytes(gpa, io, path);
    defer gpa.free(raw);
    return jsonlUsage(gpa, raw, leaf);
}

pub fn jsonlUsage(gpa: std.mem.Allocator, raw: []const u8, leaf: ?[]const u8) !accounting.File {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var file: accounting.File = .{};
    _ = try inspect(arena.allocator(), raw, .{ .usage = &file, .leaf = leaf });
    file.totals.finish();
    return file;
}

pub const FileModelUsage = struct {
    file: accounting.File,
    byModel: accounting.Models,

    pub fn deinit(self: *FileModelUsage) void {
        self.byModel.deinit();
        self.* = undefined;
    }
};

/// Opt-in: also returns model identifiers. Use a single file snapshot.
pub fn fileUsageByModel(gpa: std.mem.Allocator, io: Io, path: []const u8) !FileModelUsage {
    return fileUsageByModelAt(gpa, io, path, null);
}

pub fn fileUsageByModelAt(gpa: std.mem.Allocator, io: Io, path: []const u8, leaf: ?[]const u8) !FileModelUsage {
    const raw = try Session.readBytes(gpa, io, path);
    defer gpa.free(raw);
    return jsonlUsageByModel(gpa, raw, leaf);
}

pub fn jsonlUsageByModel(gpa: std.mem.Allocator, raw: []const u8, leaf: ?[]const u8) !FileModelUsage {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var groups = accounting.Builder.init(gpa);
    errdefer groups.memory.deinit();
    var file: accounting.File = .{};
    _ = try inspect(arena.allocator(), raw, .{ .usage = &file, .groups = &groups, .leaf = leaf });
    file.totals.finish();
    return .{ .file = file, .byModel = groups.finish() };
}

/// Observe classified receipts from caller-supplied bytes only. Selection
/// is explicit and uses the same structural checks and original row order as
/// ordinary archive usage. The result holds no source slices.
pub fn inspectArchiveUsageEvidence(gpa: std.mem.Allocator, raw: []const u8, opts: accounting.ArchiveUsageOptions) !accounting.ArchiveUsageEvidence {
    const leaf: ?[]const u8 = switch (opts.scope) {
        .whole_file => null,
        .ancestry => |id| if (id.len != 0) id else return error.UnknownEntry,
    };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var file: accounting.File = .{};
    var evidence: accounting.ArchiveEvidenceBuilder = .{ .options = opts };
    _ = try inspect(arena.allocator(), raw, .{ .usage = &file, .leaf = leaf, .archive_evidence = &evidence });
    return evidence.finish();
}

const Inspection = struct {
    tree: ?*SessionTree = null,
    usage: ?*accounting.File = null,
    groups: ?*accounting.Builder = null,
    leaf: ?[]const u8 = null,
    structure_kinds: ?*std.ArrayList(ArchiveEntryStructure.Kind) = null,
    archive_evidence: ?*accounting.ArchiveEvidenceBuilder = null,
};

const BillingRow = struct {
    line: []const u8,
    parent: ?usize,
    selected: bool = false,
};

fn inspect(arena: std.mem.Allocator, raw: []const u8, options: Inspection) ![]const Branch {
    if (raw.len > Session.max_session_bytes) return error.SessionTooLarge;
    var records: std.ArrayList(BillingRow) = .empty;
    var parents: std.ArrayList(?usize) = .empty;
    var input = std.mem.splitScalar(u8, raw, '\n');
    var header = false;
    var legacy = false;
    var require_parent = false;
    var nodes: std.ArrayList(Branch) = .empty;
    var ids: std.StringHashMapUnmanaged(usize) = .empty;
    var active: ?[]const u8 = null;
    var empty_root = false;
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    while (input.next()) |bytes| {
        const line = std.mem.trim(u8, bytes, " \r\t");
        if (line.len == 0) continue;
        // Temporary JSON values can be large; release them after each row.
        defer _ = scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        const a = scratch.allocator();
        try @import("../ai/wire.zig").checkJson(a, line);
        const row = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
        if (row != .object) return error.InvalidSession;
        const kind = try string(row.object, "type");
        const is_pi = std.mem.eql(u8, kind, "session");
        const native = std.mem.eql(u8, kind, "header");
        if (!header) {
            if (!is_pi and !native) return error.InvalidSession;
            if ((try string(row.object, "id")).len == 0) return error.InvalidSession;
            header = true;
            if (options.usage) |report| report.format = if (is_pi) .pi else .native;
            if (options.archive_evidence) |evidence| {
                if (evidence.options.origin == .caller_declared_independent_pi and !is_pi) return error.ArchiveUsageOriginMismatch;
            }
            if (is_pi) {
                const v = row.object.get("version") orelse std.json.Value{ .integer = 1 };
                if (v != .integer or v.integer < 1 or v.integer > 3) return error.UnsupportedSessionVersion;
                legacy = v.integer == 1;
                require_parent = !legacy;
            } else switch (try nativeTip(row.object)) {
                .empty_root => empty_root = true,
                .entry => |id| active = try arena.dupe(u8, id),
                .latest => {},
            }
            continue;
        }
        if (is_pi or native) return error.InvalidSession;
        // Match the Pi v2/v3 importer: an explicit null starts a branch.
        // Missing parent metadata is not a new root; accepting it would
        // silently drop earlier costs in a selected-ancestry audit.
        if (require_parent and !row.object.contains("parentId")) return error.InvalidSession;
        if (nodes.items.len >= 131072) return error.SessionTooLarge;
        const id = if (legacy) try std.fmt.allocPrint(arena, "legacy-{d}", .{nodes.items.len + 1}) else try arena.dupe(u8, try string(row.object, "id"));
        if (id.len == 0 or ids.contains(id)) return error.InvalidSession;
        const parent: ?usize = if (legacy)
            (if (nodes.items.len > 0) nodes.items.len - 1 else null)
        else if (try optionalString(row.object, "parentId")) |key|
            ids.get(key) orelse return error.InvalidSession
        else
            null;
        if (parent) |idx| nodes.items[idx].leaf = false;
        if (options.tree != null) try parents.append(arena, parent);
        if (options.usage) |report| {
            if (options.leaf != null) {
                try records.append(arena, .{ .line = line, .parent = parent });
            } else {
                try report.recordWithEvidence(row, kind, options.groups, options.archive_evidence);
            }
        }
        try ids.put(arena, id, nodes.items.len);
        try nodes.append(arena, .{ .entryId = id, .active = false, .leaf = true });
        if (options.structure_kinds) |out|
            try out.append(arena, std.meta.stringToEnum(ArchiveEntryStructure.Kind, kind) orelse .other);
    }
    if (!header) return error.InvalidSession;
    if (nodes.items.len == 0) {
        if (active != null) return error.InvalidSession;
        if (options.leaf != null) return error.UnknownEntry;
        return &.{};
    }
    if (options.leaf) |id| {
        const report = options.usage orelse return error.InvalidSession;
        report.scope = .ancestry;
        // Parents were validated as earlier entries. Mark just the requested
        // ancestry, then count that path in the original order so grouped
        // rows and floating-point totals agree with an isolated path.
        var cursor: ?usize = ids.get(id) orelse return error.UnknownEntry;
        while (cursor) |index| {
            records.items[index].selected = true;
            cursor = records.items[index].parent;
        }
        for (records.items) |record| {
            if (!record.selected) continue;
            defer _ = scratch.reset(.{ .retain_with_limit = 64 * 1024 });
            const row = try std.json.parseFromSliceLeaky(std.json.Value, scratch.allocator(), record.line, .{});
            try report.recordWithEvidence(row, try string(row.object, "type"), options.groups, options.archive_evidence);
        }
    }
    const selected: ?usize = if (active) |id|
        ids.get(id) orelse return error.InvalidSession
    else if (empty_root) null else nodes.items.len - 1;
    if (options.tree) |tree| {
        try tree.finish(ids, parents.items, selected);
        return &.{};
    }
    if (selected) |i| nodes.items[i].active = true;
    var count: usize = 0;
    for (nodes.items) |item| {
        if (!item.leaf and !item.active) continue;
        nodes.items[count] = item;
        count += 1;
    }
    return nodes.items[0..count];
}

/// Newest first. Read the header, never the entire conversation, for discovery.
/// Compare header metadata only. Never follow a recorded path, expand a
/// relative path against the current process, or collapse distinct names on
/// case-sensitive volumes. Native saves already use the process's cwd.
pub fn sameProject(recorded: []const u8, expected: []const u8) bool {
    if (expected.len == 0 or recorded.len != expected.len) return false;
    if (@import("builtin").os.tag != .windows) return std.mem.eql(u8, recorded, expected);
    for (recorded, expected, 0..) |r, e, i| {
        if (r == e or (std.fs.path.isSep(r) and std.fs.path.isSep(e))) continue;
        if (i == 0 and expected.len > 1 and expected[1] == ':' and std.ascii.toLower(r) == std.ascii.toLower(e)) continue;
        return false;
    }
    return true;
}

/// All headers in an explicit store. Use listSessionsForCwd for a picker.
pub fn listSessions(gpa: std.mem.Allocator, io: Io, dir_path: []const u8) ![]SessionInfo {
    return listSessionsForCwd(gpa, io, dir_path, null);
}

pub fn listSessionsForCwd(gpa: std.mem.Allocator, io: Io, dir_path: []const u8, cwd: ?[]const u8) ![]SessionInfo {
    return listSessionHeaders(gpa, io, dir_path, cwd, null);
}

/// UI-only relationships recorded in already-visible session headers. Keys
/// borrow from the corresponding result rows; neither key nor value is opened.
pub const PickerParentHints = struct {
    hints: std.StringHashMapUnmanaged([]const u8) = .empty,
    bytes: usize = 0,
    complete: bool = true,
    // Identity only: the rows and hint keys remain owned by the caller.
    // Never turn this address back into a pointer.
    collected: ?struct { address: usize, len: usize } = null,

    pub fn deinit(self: *PickerParentHints, gpa: std.mem.Allocator) void {
        var values = self.hints.valueIterator();
        while (values.next()) |value| gpa.free(value.*);
        self.hints.deinit(gpa);
        self.* = .{};
    }

    pub fn available(self: *const PickerParentHints) bool {
        return self.complete and self.hints.count() != 0;
    }

    pub fn admitsThreadedRows(self: *const PickerParentHints, rows: []const SessionInfo) bool {
        const collected_identity = self.collected orelse return false;
        return self.complete and rows.len != 0 and collected_identity.len == rows.len and
            collected_identity.address == @intFromPtr(rows.ptr);
    }

    pub fn get(self: *const PickerParentHints, path: []const u8) ?[]const u8 {
        return if (self.complete) self.hints.get(path) else null;
    }

    fn remember(self: *PickerParentHints, gpa: std.mem.Allocator, path: []const u8, hint: []const u8) !void {
        if (!self.complete or hint.len == 0 or hint.len > 4096 or
            !std.fs.path.isAbsolute(hint) or std.mem.indexOfAny(u8, hint, "\x00\r\n") != null or
            !std.unicode.utf8ValidateSlice(hint)) return;
        if (self.bytes > 2 * 1024 * 1024 - hint.len or self.hints.count() == 20_000) {
            self.deinit(gpa);
            self.complete = false; // Never show a partly collected thread graph.
            return;
        }
        if (self.hints.contains(path)) return;
        const copy = try gpa.dupe(u8, hint);
        errdefer gpa.free(copy);
        try self.hints.put(gpa, path, copy);
        self.bytes += copy.len;
    }
};

pub fn listPickerSessions(gpa: std.mem.Allocator, io: Io, dir_path: []const u8, cwd: []const u8, hints: *PickerParentHints) ![]SessionInfo {
    const fresh_hints = hints.collected == null and hints.complete and
        hints.bytes == 0 and hints.hints.count() == 0;
    hints.collected = null;
    errdefer hints.deinit(gpa);
    const rows = try listSessionHeaders(gpa, io, dir_path, cwd, hints);
    if (fresh_hints and hints.complete and rows.len != 0)
        hints.collected = .{ .address = @intFromPtr(rows.ptr), .len = rows.len };
    return rows;
}

fn listSessionHeaders(gpa: std.mem.Allocator, io: Io, dir_path: []const u8, cwd: ?[]const u8, hints: ?*PickerParentHints) ![]SessionInfo {
    var list: std.ArrayList(SessionInfo) = .empty;
    errdefer {
        for (list.items) |*s| s.deinit(gpa);
        list.deinit(gpa);
    }
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return try list.toOwnedSlice(gpa),
        else => return err,
    };
    defer dir.close(io);
    // Honour the same first-record bound as explicit header inspection.
    // One extra byte distinguishes EOF at the boundary from a clipped line.
    const buf = try gpa.alloc(u8, max_session_header_bytes + 1);
    defer gpa.free(buf);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".jsonl") or !std.unicode.utf8ValidateSlice(entry.name)) continue;
        const file = dir.openFile(io, entry.name, .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        defer file.close(io);
        const stat = file.stat(io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        const n = file.readPositionalAll(io, buf, 0) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        const first = firstArchiveHeader(buf[0..n]) catch continue;
        @import("../ai/wire.zig").checkJson(gpa, first) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        var parsed = std.json.parseFromSlice(std.json.Value, gpa, first, .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        defer parsed.deinit();
        if (parsed.value != .object) continue;
        const obj = parsed.value.object;
        const typ = string(obj, "type") catch continue;
        if (!std.mem.eql(u8, typ, "header") and !std.mem.eql(u8, typ, "session")) continue;
        if (cwd) |base| {
            const recorded = string(obj, "cwd") catch continue;
            if (!sameProject(recorded, base)) continue;
        }
        const id = string(obj, "id") catch continue;
        if (id.len == 0) continue;
        const name = (optionalString(obj, "name") catch continue) orelse "";
        const full = try std.fs.path.join(gpa, &.{ dir_path, entry.name });
        errdefer gpa.free(full);
        const id_copy = try gpa.dupe(u8, id);
        errdefer gpa.free(id_copy);
        const name_copy = try gpa.dupe(u8, name);
        errdefer gpa.free(name_copy);
        if (hints) |out| {
            // Bad optional metadata must not make a valid header ineligible.
            if (optionalString(obj, "parentSession") catch null) |hint| try out.remember(gpa, full, hint);
        }
        try list.append(gpa, .{
            .path = full,
            .id = id_copy,
            .name = name_copy,
            .mtime_ns = stat.mtime.nanoseconds,
            .picker_title_stat = if (hints != null and std.mem.eql(u8, typ, "header") and stat.kind == .file) stat else null,
        });
    }
    std.mem.sort(SessionInfo, list.items, {}, newer);
    return try list.toOwnedSlice(gpa);
}

pub fn freeSessions(gpa: std.mem.Allocator, items: []SessionInfo) void {
    for (items) |*info| info.deinit(gpa);
    gpa.free(items);
}

pub fn mostRecentSessionPath(gpa: std.mem.Allocator, io: Io, dir_path: []const u8) !?[]u8 {
    return mostRecentSessionPathForCwd(gpa, io, dir_path, null);
}

pub fn mostRecentSessionPathForCwd(gpa: std.mem.Allocator, io: Io, dir_path: []const u8, cwd: ?[]const u8) !?[]u8 {
    const sessions = try listSessionsForCwd(gpa, io, dir_path, cwd);
    defer freeSessions(gpa, sessions);
    if (sessions.len == 0) return null;
    return try gpa.dupe(u8, sessions[0].path);
}

pub fn newSessionPath(gpa: std.mem.Allocator, session_dir: []const u8, id: []const u8) ![]u8 {
    const file = try std.fmt.allocPrint(gpa, "{s}.jsonl", .{id});
    defer gpa.free(file);
    return try std.fs.path.join(gpa, &.{ session_dir, file });
}

pub fn generateSessionId(gpa: std.mem.Allocator, io: Io) ![]u8 {
    var bytes: [16]u8 = undefined;
    try io.randomSecure(&bytes);
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    const hex = std.fmt.bytesToHex(bytes, .lower);
    return std.fmt.allocPrint(gpa, "{s}-{s}-{s}-{s}-{s}", .{
        hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..],
    });
}

/// IDs are identifiers, not paths, globs, abbreviations or filenames.
pub fn validateSessionId(id: []const u8) !void {
    if (id.len == 0 or id.len > 128 or !std.ascii.isAlphanumeric(id[0]) or !std.ascii.isAlphanumeric(id[id.len - 1])) return error.InvalidSessionId;
    for (id) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '.' and ch != '-' and ch != '_') return error.InvalidSessionId;
}

fn findById(gpa: std.mem.Allocator, io: Io, dir: []const u8, id: []const u8) !?[]u8 {
    const entries = try listSessions(gpa, io, dir);
    defer freeSessions(gpa, entries);
    var match: ?[]const u8 = null;
    for (entries) |info| {
        if (!std.mem.eql(u8, info.id, id)) continue;
        if (match != null) return error.AmbiguousSession;
        match = info.path;
    }
    return if (match) |path| try gpa.dupe(u8, path) else null;
}

fn idPath(gpa: std.mem.Allocator, dir: []const u8, id: []const u8) ![]u8 {
    // A deterministic path makes concurrent first saves compete via atomic
    // no-replace. Hashing avoids Windows devices and case-folding collisions.
    const hex = std.fmt.bytesToHex(Session.digest(id), .lower);
    const file = "sid-" ++ hex ++ ".jsonl";
    return std.fs.path.join(gpa, &.{ dir, file });
}

/// Resolve explicit paths, exact IDs and only unambiguous ID prefixes.
pub fn resolvePath(gpa: std.mem.Allocator, io: Io, dir: []const u8, name: []const u8) ![]u8 {
    return resolvePathTrackingBasename(gpa, io, dir, name, null);
}

fn resolvePathTrackingBasename(gpa: std.mem.Allocator, io: Io, dir: []const u8, name: []const u8, used_basename: ?*bool) ![]u8 {
    return resolvePathWithCatalogueId(gpa, io, dir, name, used_basename, null);
}

fn isExplicitSessionPath(name: []const u8) bool {
    return std.mem.indexOfAny(u8, name, "/\\") != null or std.mem.endsWith(u8, name, ".jsonl");
}

fn resolvePathWithCatalogueId(
    gpa: std.mem.Allocator,
    io: Io,
    dir: []const u8,
    name: []const u8,
    used_basename: ?*bool,
    catalogue_id: ?*?[]u8,
) ![]u8 {
    if (name.len == 0 or std.mem.indexOfScalar(u8, name, 0) != null) return error.InvalidSession;
    if (isExplicitSessionPath(name)) return gpa.dupe(u8, name);
    const candidate = try newSessionPath(gpa, dir, name);
    errdefer gpa.free(candidate);
    Io.Dir.cwd().access(io, candidate, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            const sessions = try listSessions(gpa, io, dir);
            defer freeSessions(gpa, sessions);
            var exact: ?*const SessionInfo = null;
            var prefix: ?*const SessionInfo = null;
            var ambiguous = false;
            for (sessions) |*info| {
                if (std.mem.eql(u8, info.id, name)) {
                    if (exact != null) return error.AmbiguousSession;
                    exact = info;
                } else if (std.mem.startsWith(u8, info.id, name)) {
                    if (prefix != null) ambiguous = true;
                    prefix = info;
                }
            }
            if (exact == null and ambiguous) return error.AmbiguousSession;
            const chosen = exact orelse prefix orelse return candidate;
            const copy = try gpa.dupe(u8, chosen.path);
            errdefer gpa.free(copy);
            if (catalogue_id) |receipt| receipt.* = try gpa.dupe(u8, chosen.id);
            gpa.free(candidate);
            return copy;
        },
        else => return err,
    };
    if (used_basename) |used| used.* = true;
    return candidate;
}

/// The named offline export already owns a read of the resolved source.
/// Check that single loaded archive before handing it to a destination writer.
pub fn loadNamedArchiveForExport(
    gpa: std.mem.Allocator,
    paths: std.mem.Allocator,
    io: Io,
    dir: []const u8,
    name: []const u8,
    leaf: ?[]const u8,
) !struct { path: []u8, archive: Session } {
    var catalogue_id: ?[]u8 = null;
    defer if (catalogue_id) |id| paths.free(id);
    const path = try resolvePathWithCatalogueId(paths, io, dir, name, null, &catalogue_id);
    errdefer paths.free(path);
    var archive = try Session.loadAt(gpa, io, path, leaf);
    errdefer archive.deinit();
    if (catalogue_id) |id| {
        if (!std.mem.eql(u8, archive.id, id)) return error.SessionChanged;
    } else if (!isExplicitSessionPath(name) and !std.mem.startsWith(u8, archive.id, name)) {
        return error.SessionChanged;
    }
    return .{ .path = path, .archive = archive };
}

fn requireForkCatalogueId(loaded: *const Session, expected_id: []const u8) !void {
    if (!std.mem.eql(u8, loaded.id, expected_id)) return error.SessionChanged;
}

pub const PickerTitleRevision = struct {
    title: []const u8,
    digest: [32]u8,
};

fn samePickerTitleFile(a: Io.File.Stat, b: Io.File.Stat) bool {
    return a.kind == .file and b.kind == .file and a.inode == b.inode and
        a.size == b.size and a.mtime.nanoseconds == b.mtime.nanoseconds;
}

/// One owner for the session *and its save destination*. A switch must replace
/// both together; otherwise /new and /fork silently overwrite the old file.
pub const Store = struct {
    session: Session,
    dir: []const u8,
    path: ?[]u8 = null,
    exists: bool = false,
    defer_generated_title_only: bool = false,
    origin: Origin = .ordinary,

    const Origin = enum { ordinary, rpc_generated };

    pub const Selection = struct {
        session_id: ?[]const u8 = null,
        leaf_id: ?[]const u8 = null,
        source: ?[]const u8 = null,
        latest: bool = false,
        require_existing: bool = false,
        /// Recheck the project after loading a file chosen from a listing.
        project_only: bool = false,
        /// Identity of an already confirmed source row, checked before deriving a new ID.
        expected_source_id: ?[]const u8 = null,
        fork_source: ?[]const u8 = null,
        persist: bool = true,
        /// The ordinary text launcher can defer a title-only first save of
        /// its generated slot. An explicit source or ID is never deferred.
        defer_generated_title_only: bool = false,
        /// Optional caller-owned copy of the actual input selected by name or
        /// as latest. It may differ from the write path, or have none.
        /// Supply a null slot and free the path with the same allocator.
        selected_input: ?*?[]u8 = null,
    };

    pub fn open(gpa: std.mem.Allocator, io: Io, cwd: []const u8, dir: []const u8, opts: Selection) !Store {
        return openWithOrigin(gpa, io, cwd, dir, opts, .ordinary);
    }

    pub fn openRpc(gpa: std.mem.Allocator, io: Io, cwd: []const u8, dir: []const u8, opts: Selection) !Store {
        return openWithOrigin(gpa, io, cwd, dir, opts, .rpc_generated);
    }

    fn openWithOrigin(gpa: std.mem.Allocator, io: Io, cwd: []const u8, dir: []const u8, opts: Selection, origin: Origin) !Store {
        if (opts.leaf_id != null and opts.source == null and opts.fork_source == null) return error.MissingSessionSource;
        if (opts.session_id) |key| {
            if (opts.source != null or opts.latest or opts.require_existing) return error.ConflictingSessions;
            try validateSessionId(key);
        }
        const id = if (opts.session_id) |key| try gpa.dupe(u8, key) else try generateSessionId(gpa, io);
        defer gpa.free(id);
        var state: Store = .{ .session = try Session.init(gpa, id, cwd), .dir = dir };
        errdefer state.deinit();
        if (opts.session_id != null and opts.persist) {
            if (try findById(gpa, io, dir, id)) |path| {
                defer gpa.free(path);
                if (opts.fork_source != null) return error.SessionIdTaken;
                var loaded = try Session.load(gpa, io, path);
                errdefer loaded.deinit();
                if (!std.mem.eql(u8, id, loaded.id)) return error.SessionChanged;
                // Exact IDs are local to the current project. An explicit
                // shared store still has one slot per ID, so a collision
                // must not resume another project's work or create a duplicate.
                if (!sameProject(loaded.cwd, cwd)) return error.SessionProjectMismatch;
                // An upstream archive cannot be updated in place; choose a
                // fresh --session-id and --fork the source explicitly.
                if (loaded.foreign_source) return error.ForeignSessionIdNeedsFork;
                state.swap(loaded, try gpa.dupe(u8, path), true);
                return state;
            }
        }
        if (opts.fork_source) |source| {
            var used_basename = false;
            var catalogue_id: ?[]u8 = null;
            defer if (catalogue_id) |selected| gpa.free(selected);
            const path = try resolvePathWithCatalogueId(gpa, io, dir, source, &used_basename, &catalogue_id);
            defer gpa.free(path);
            var loaded = try Session.loadAt(gpa, io, path, opts.leaf_id);
            defer loaded.deinit();
            // A bare filename shortcut must still match the loaded session ID.
            if (used_basename and !std.mem.startsWith(u8, loaded.id, source)) return error.SessionChanged;
            if (catalogue_id) |selected| try requireForkCatalogueId(&loaded, selected);
            var cloned = try loaded.fork(gpa, id);
            errdefer cloned.deinit();
            try cloned.rebindCopyToProject(cwd);
            if (opts.persist) try cloned.setParent(path);
            state.session.deinit();
            state.session = cloned;
        } else {
            // Main passes the existing deferral flag for an ordinary persisted text launch.
            // Selections with stronger identity or project checks keep their old path.
            const check_bare_source = opts.persist and opts.defer_generated_title_only and
                !opts.project_only and !opts.require_existing and !opts.latest and opts.leaf_id == null and
                opts.session_id == null and opts.expected_source_id == null and opts.selected_input == null;
            var used_basename = false;
            const path = if (opts.source) |source|
                try resolvePathTrackingBasename(gpa, io, dir, source, if (check_bare_source) &used_basename else null)
            else if (opts.latest)
                try mostRecentSessionPathForCwd(gpa, io, dir, cwd)
            else
                null;
            if (path) |p| {
                defer gpa.free(p);
                const expected = if (opts.latest or opts.project_only) cwd else null;
                const expected_id = if (opts.source != null) opts.expected_source_id else null;
                const expected_prefix = if (used_basename) opts.source else null;
                if (try state.loadIfPresentWithSourceId(io, p, opts.persist, opts.leaf_id, false, expected, expected_id, expected_prefix, null)) {
                    if (opts.selected_input) |out| out.* = try gpa.dupe(u8, p);
                    return state;
                }
                if (opts.require_existing or opts.latest or opts.leaf_id != null) return error.SelectedSessionNotFound;
                if (opts.persist) state.path = try gpa.dupe(u8, p);
                return state;
            }
        }
        if (opts.persist) {
            state.path = if (opts.session_id != null) try idPath(gpa, dir, id) else try newSessionPath(gpa, dir, id);
            state.defer_generated_title_only = opts.defer_generated_title_only and opts.session_id == null and
                opts.source == null and opts.fork_source == null and opts.leaf_id == null and
                !opts.require_existing and !opts.project_only;
            if (origin == .rpc_generated and opts.session_id == null and opts.source == null and
                opts.fork_source == null and opts.leaf_id == null and !opts.latest and
                !opts.require_existing and !opts.project_only and opts.expected_source_id == null and
                opts.selected_input == null)
            {
                state.origin = .rpc_generated;
            }
        }
        return state;
    }

    fn loadIfPresent(self: *Store, io: Io, path: []const u8, persist: bool, leaf: ?[]const u8, save_derived: bool, expected_cwd: ?[]const u8, native_origin: ?*bool) !bool {
        return self.loadIfPresentWithSourceId(io, path, persist, leaf, save_derived, expected_cwd, null, null, native_origin);
    }

    fn loadIfPresentWithSourceId(
        self: *Store,
        io: Io,
        path: []const u8,
        persist: bool,
        leaf: ?[]const u8,
        save_derived: bool,
        expected_cwd: ?[]const u8,
        expected_id: ?[]const u8,
        expected_prefix: ?[]const u8,
        native_origin: ?*bool,
    ) !bool {
        const gpa = self.session.gpa;
        var loaded = Session.loadAt(gpa, io, path, leaf) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        errdefer loaded.deinit();
        if (expected_cwd) |base| if (!sameProject(loaded.cwd, base)) return error.SessionChanged;
        if (expected_id) |id| if (!std.mem.eql(u8, loaded.id, id)) return error.SessionChanged;
        if (expected_prefix) |prefix| if (!std.mem.startsWith(u8, loaded.id, prefix)) return error.SessionChanged;
        const original_native = !loaded.foreign_source;
        if (loaded.foreign_source and persist) {
            // Never rewrite an upstream extension-rich session as a flat native file.
            const id = try generateSessionId(gpa, io);
            defer gpa.free(id);
            var derived = try loaded.fork(gpa, id);
            errdefer derived.deinit();
            try derived.setParent(path);
            const new_path = try newSessionPath(gpa, self.dir, id);
            errdefer gpa.free(new_path);
            var candidate = Store{ .session = derived, .path = new_path, .dir = self.dir };
            if (save_derived) try candidate.save(io);
            loaded.deinit();
            self.swap(candidate.session, new_path, candidate.exists);
            if (native_origin) |receipt| receipt.* = original_native;
            return true;
        }
        const new_path = if (persist) try gpa.dupe(u8, path) else null;
        self.swap(loaded, new_path, true);
        if (native_origin) |receipt| receipt.* = original_native;
        return true;
    }

    pub fn resumeSession(self: *Store, io: Io, name: []const u8) !void {
        return self.resumeAt(io, name, null);
    }

    pub fn resumeAt(self: *Store, io: Io, name: []const u8, leaf: ?[]const u8) !void {
        return self.resumeAtImpl(io, name, leaf, null);
    }

    pub fn resumeRpcAt(self: *Store, io: Io, name: []const u8, leaf: ?[]const u8) !void {
        if (isExplicitSessionPath(name)) return self.resumeAt(io, name, leaf);
        const gpa = self.session.gpa;
        var catalogue_id: ?[]u8 = null;
        defer if (catalogue_id) |id| gpa.free(id);
        const path = try resolvePathWithCatalogueId(gpa, io, self.dir, name, null, &catalogue_id);
        defer gpa.free(path);
        const expected_prefix = if (catalogue_id == null) name else null;
        try self.save(io);
        if (!try self.loadIfPresentWithSourceId(io, path, self.path != null, leaf, true, null, catalogue_id, expected_prefix, null)) return error.FileNotFound;
    }

    pub fn resumeSessionWithNativeOrigin(self: *Store, io: Io, name: []const u8, native_origin: *bool) !void {
        native_origin.* = false;
        return self.resumeAtImpl(io, name, null, native_origin);
    }

    fn resumeAtImpl(self: *Store, io: Io, name: []const u8, leaf: ?[]const u8, native_origin: ?*bool) !void {
        const gpa = self.session.gpa;
        const path = try resolvePath(gpa, io, self.dir, name);
        defer gpa.free(path);
        try self.save(io);
        if (!try self.loadIfPresent(io, path, self.path != null, leaf, true, null, native_origin)) return error.FileNotFound;
    }

    /// Stage a native file for an explicit RPC switch without saving either
    /// archive. The old resolver, foreign copy and flush remain in resumeAt.
    pub fn resumeExactWithoutSave(self: *Store, io: Io, name: []const u8) !void {
        // A lowercase .jsonl suffix is already the resolver's literal-path
        // branch. Never fall through to directory, ID or prefix discovery.
        if (!std.mem.endsWith(u8, name, ".jsonl") or std.mem.indexOfAny(u8, name, "\x00\r\n") != null)
            return error.GuardedSwitchRequiresExactPath;
        try self.requireGuardedSwitchSource();

        const gpa = self.session.gpa;
        var loaded = try Session.load(gpa, io, name);
        errdefer loaded.deinit();
        if (loaded.foreign_source) return error.GuardedSwitchRequiresNativeTarget;
        const path = try gpa.dupe(u8, name);
        errdefer gpa.free(path);
        const candidate: Store = .{ .session = loaded, .dir = self.dir, .path = path, .exists = true };
        _ = try self.adoptGuardedWithoutSave(io, candidate, false);
    }

    /// Use the exact same native-ID/project lookup as the SDK's ordinary
    /// switch, then adopt a clean, current saved target without any writes.
    pub fn resumeIdWithoutSave(self: *Store, io: Io, cwd: []const u8, id: []const u8) !bool {
        try validateSessionId(id);
        try self.requireGuardedSwitchSource();
        var candidate = try Store.open(self.session.gpa, io, cwd, self.dir, .{ .session_id = id });
        errdefer candidate.deinit();
        if (!candidate.exists) return error.SelectedSessionNotFound;
        const replaced = try self.adoptGuardedWithoutSave(io, candidate, true);
        if (!replaced) candidate.deinit();
        return replaced;
    }

    fn requireGuardedSwitchSource(self: *const Store) !void {
        if (self.path == null or self.session.foreign_source) return error.GuardedSwitchRequiresNativeSource;
        if (self.session.dirty) return error.GuardedSwitchDirtySource;
        if (!self.exists and (self.session.entries.items.len != 0 or self.session.name.len != 0 or
            self.session.parent_session != null or self.session.tip_id != null)) return error.GuardedSwitchRequiresNativeSource;
    }

    fn adoptGuardedWithoutSave(self: *Store, io: Io, candidate: Store, keep_identical: bool) !bool {
        // Both checks are optimistic. No writer, generated destination, or
        // fallible work follows them; publish the admitted selection in memory.
        try self.ensureCurrent(io);
        try candidate.ensureCurrent(io);
        if (keep_identical and self.exists and candidate.exists and self.session.saved_hash != null and
            std.meta.eql(self.session.saved_hash, candidate.session.saved_hash) and
            std.mem.eql(u8, self.session.id, candidate.session.id))
        {
            if (self.path) |old_path| {
                if (candidate.path) |new_path| {
                    if (std.mem.eql(u8, old_path, new_path)) return false;
                }
            }
        }
        self.swap(candidate.session, candidate.path, candidate.exists);
        return true;
    }

    /// Use the exact selected file without re-resolving its name as an ID.
    pub fn resumeListed(self: *Store, io: Io, path: []const u8, cwd: []const u8) !void {
        return self.resumeListedImpl(io, path, cwd, null);
    }

    pub fn resumeListedWithNativeOrigin(self: *Store, io: Io, path: []const u8, cwd: []const u8, native_origin: *bool) !void {
        native_origin.* = false;
        return self.resumeListedImpl(io, path, cwd, native_origin);
    }

    fn resumeListedImpl(self: *Store, io: Io, path: []const u8, cwd: []const u8, native_origin: ?*bool) !void {
        try self.save(io);
        if (!try self.loadIfPresent(io, path, self.path != null, null, true, cwd, native_origin)) return error.FileNotFound;
    }

    fn swap(self: *Store, session: Session, path: ?[]u8, exists: bool) void {
        const gpa = self.session.gpa;
        self.session.deinit();
        if (self.path) |p| gpa.free(p);
        self.session = session;
        self.path = path;
        self.exists = exists;
        self.defer_generated_title_only = false;
        self.origin = .ordinary;
    }

    /// Restore a copy under the source ID without using any archived string
    /// as a path. Existing IDs are never overwritten or ambiguously duplicated.
    /// The archived cwd remains metadata: the execution context is unchanged.
    pub fn importFile(self: *Store, io: Io, path: []const u8) !void {
        if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
        const gpa = self.session.gpa;
        var loaded = try Session.load(gpa, io, path);
        defer loaded.deinit();
        try validateSessionId(loaded.id);
        if (std.mem.eql(u8, self.session.id, loaded.id)) return error.SessionIdTaken;
        if (self.path != null) {
            if (try findById(gpa, io, self.dir, loaded.id)) |existing| {
                gpa.free(existing);
                return error.SessionIdTaken;
            }
        }
        const copy = try loaded.fork(gpa, loaded.id);
        var candidate = Store{ .session = copy, .dir = self.dir };
        errdefer candidate.deinit();
        if (self.path != null) candidate.path = try idPath(gpa, self.dir, loaded.id);
        candidate.session.dirty = true;
        try self.save(io);
        try candidate.save(io);
        self.swap(candidate.session, candidate.path, candidate.exists);
    }

    pub const Destination = union(enum) {
        fresh: []const u8,
        linked: struct { cwd: []const u8, parent: []const u8 },
        clone, // Whole tree (native backup/copy semantics).
        clone_active, // Pi-style copy of the current branch.
        branch: ?[]const u8,
        import_file: []const u8,
        archive: *const Session,
    };

    pub fn switchTo(self: *Store, io: Io, target: Destination) !void {
        return self.switchWithOrigin(io, target, .ordinary);
    }

    pub fn newRpcSession(self: *Store, io: Io, cwd: []const u8, parent: ?[]const u8) !void {
        const target: Destination = if (parent) |path| .{ .linked = .{ .cwd = cwd, .parent = path } } else .{ .fresh = cwd };
        return self.switchWithOrigin(io, target, .rpc_generated);
    }

    fn switchWithOrigin(self: *Store, io: Io, target: Destination, origin: Origin) !void {
        // Reject an empty active branch or a missing explicit anchor before
        // writing any file. A null branch anchor instead means fork at root.
        switch (target) {
            .clone_active => if (self.session.lastEntryId() == null) return error.EmptySession,
            .branch => |tip| if (tip) |id| {
                if (self.session.entry(id) == null) return error.UnknownEntry;
            },
            else => {},
        }
        // A clean handle's save is a no-op. Validate its source too when
        // copying, so a second writer's new bytes cannot be silently ignored.
        if (!self.session.dirty) switch (target) {
            .clone, .clone_active, .branch => try self.ensureCurrent(io),
            else => {},
        };
        try self.save(io);
        const gpa = self.session.gpa;
        const id = try generateSessionId(gpa, io);
        defer gpa.free(id);
        var s = switch (target) {
            .fresh => |cwd| try Session.init(gpa, id, cwd),
            .linked => |link| try Session.init(gpa, id, link.cwd),
            .clone => try self.session.fork(gpa, id),
            .clone_active => try self.session.forkOwnedAncestry(gpa, id, .active),
            .archive => |archive| try archive.fork(gpa, id),
            .branch => |tip| try self.session.forkThrough(gpa, id, tip),
            .import_file => |path| blk: {
                var loaded = try Session.load(gpa, io, path);
                defer loaded.deinit();
                break :blk try loaded.fork(gpa, id);
            },
        };
        errdefer s.deinit();
        switch (target) {
            .linked => |link| try s.setParent(link.parent),
            .import_file => |path| if (self.path != null) try s.setParent(path),
            .clone, .clone_active, .branch => if (self.exists) {
                if (self.path) |p| try s.setParent(p);
            },
            .archive => {
                // A caller-supplied payload has no trusted path of origin.
                if (s.parent_session) |path| gpa.free(path);
                s.parent_session = null;
            },
            .fresh => {},
        }
        const new_path = if (self.path != null) try newSessionPath(gpa, self.dir, id) else null;
        errdefer if (new_path) |p| gpa.free(p);
        var candidate = Store{ .session = s, .path = new_path, .dir = self.dir, .origin = if (new_path == null) .ordinary else origin };
        try candidate.save(io);
        self.swap(candidate.session, new_path, candidate.exists);
        self.origin = candidate.origin;
    }

    /// Validate one explicit user anchor and copy its text before replacing
    /// the store. A caller must decide how to display/edit the returned data;
    /// this operation never interprets it as an instruction or sends it.
    pub fn forkBefore(self: *Store, io: Io, a: std.mem.Allocator, entry_id: []const u8) ![]u8 {
        const entry = self.session.entry(entry_id) orelse return error.UnknownEntry;
        if (!entry.canForkBefore()) return error.ExpectedUserEntry;
        const text = try a.dupe(u8, entry.content);
        errdefer a.free(text);
        try self.switchTo(io, .{ .branch = entry.parent_id });
        return text;
    }

    /// Accept ownership only on success. In particular, if the source file
    /// changed, an unsaved compaction must not silently become active.
    pub fn commitProjection(self: *Store, io: Io, replacement: Session) !void {
        if (!std.mem.eql(u8, self.session.id, replacement.id)) return error.InvalidSession;
        var candidate = Store{ .session = replacement, .dir = self.dir, .path = self.path, .exists = self.exists };
        try candidate.save(io);
        self.session.deinit();
        self.session = candidate.session;
        self.exists = candidate.exists;
    }

    pub fn rename(self: *Store, io: Io, name: []const u8) !void {
        const sess = &self.session;
        const old = sess.name;
        const dirty = sess.dirty;
        sess.name = try sess.gpa.dupe(u8, name);
        sess.dirty = true;
        errdefer {
            sess.gpa.free(sess.name);
            sess.name = old;
            sess.dirty = dirty;
        }
        try self.save(io);
        sess.gpa.free(old);
    }

    /// Rename only the already selected native picker record. Detach the
    /// save from the active store and never use name/ID path resolution.
    pub fn renameListedTitle(gpa: std.mem.Allocator, io: Io, dir: []const u8, cwd: []const u8, listed: SessionInfo, prior: ?PickerTitleRevision, raw: []const u8) !?[32]u8 {
        const generation = listed.picker_title_stat orelse return error.SessionChanged;
        const expected_title = if (prior) |known| known.title else listed.name;
        const title = try displayName(raw, false);
        if (std.mem.eql(u8, try displayName(expected_title, true), title)) return null;

        const admitted = try std.fs.path.join(gpa, &.{ dir, std.fs.path.basename(listed.path) });
        defer gpa.free(admitted);
        if (!std.mem.eql(u8, admitted, listed.path)) return error.SessionChanged;
        const before = try Io.Dir.cwd().statFile(io, admitted, .{ .follow_symlinks = false });
        if (before.kind != .file or (prior == null and !samePickerTitleFile(generation, before))) return error.SessionChanged;
        var fresh: Store = .{ .session = try Session.load(gpa, io, admitted), .dir = dir, .exists = true };
        defer fresh.deinit();
        if (fresh.session.foreign_source or !sameProject(fresh.session.cwd, cwd) or
            !std.mem.eql(u8, fresh.session.id, listed.id) or !std.mem.eql(u8, fresh.session.name, expected_title))
            return error.SessionChanged;
        if (prior) |known| {
            if (!std.meta.eql(fresh.session.saved_hash, @as(?[32]u8, known.digest))) return error.SessionChanged;
        }
        const after = try Io.Dir.cwd().statFile(io, admitted, .{ .follow_symlinks = false });
        if (!samePickerTitleFile(before, after)) return error.SessionChanged;

        fresh.path = try gpa.dupe(u8, admitted);
        // Use the existing optimistic content check and atomic replacement.
        // This is not a lock against unmanaged concurrent writers.
        try fresh.rename(io, title);
        return fresh.session.saved_hash;
    }

    /// Keep the old label and leaf until the atomic write succeeds. A stale
    /// write must not change the next provider request in this process either.
    pub fn bookmark(self: *Store, io: Io, entry_id: []const u8, label: ?[]const u8) !void {
        const sess = &self.session;
        const item = &sess.entries.items[sess.index.get(entry_id) orelse return error.UnknownEntry];
        const old_label = item.label;
        const old_stamp = item.label_stamp;
        const dirty = sess.dirty;
        item.label = null;
        errdefer {
            if (item.label) |v| sess.gpa.free(v);
            item.label = old_label;
            item.label_stamp = old_stamp;
            sess.dirty = dirty;
        }
        try sess.labelNow(io, entry_id, label);
        try self.save(io);
        if (old_label) |v| sess.gpa.free(v);
    }

    pub fn selectLeaf(self: *Store, io: Io, entry_id: []const u8) !void {
        return self.moveLeaf(io, entry_id);
    }

    /// A new prompt after a reset starts a sibling root. All prior
    /// messages remain present and individually addressable.
    pub fn resetLeaf(self: *Store, io: Io) !void {
        return self.moveLeaf(io, null);
    }

    fn moveLeaf(self: *Store, io: Io, entry_id: ?[]const u8) !void {
        const sess = &self.session;
        const old = sess.tip_id;
        const dirty = sess.dirty;
        const selected = sess.original_usage.selected;
        sess.tip_id = null;
        errdefer {
            if (sess.tip_id) |v| sess.gpa.free(v);
            sess.tip_id = old;
            sess.dirty = dirty;
            sess.original_usage.selected = selected;
        }
        if (entry_id) |id| {
            try sess.setTip(id);
        } else {
            sess.original_usage.clearSelected();
            sess.dirty = true;
        }
        try self.save(io);
        if (old) |v| sess.gpa.free(v);
    }

    /// Best-effort optimistic check, not a lock. Fail before starting a
    /// provider call or acting on its tools when we already know the local
    /// transcript has changed. The atomic write checks again at commit.
    pub fn ensureCurrent(self: *const Store, io: Io) !void {
        const path = self.path orelse return;
        if (!self.exists) {
            Io.Dir.cwd().access(io, path, .{}) catch |err| switch (err) {
                error.FileNotFound => return,
                else => return err,
            };
            return error.SessionChanged;
        }
        const raw = Session.readBytes(self.session.gpa, io, path) catch |err| switch (err) {
            error.FileNotFound => return error.SessionChanged,
            else => return err,
        };
        defer self.session.gpa.free(raw);
        if (!std.mem.eql(u8, &Session.digest(raw), &(self.session.saved_hash orelse return error.SessionChanged))) return error.SessionChanged;
    }

    pub fn awaitingRpcConversation(self: *const Store) bool {
        if (self.origin != .rpc_generated or self.path == null or self.exists) return false;
        for (self.session.entries.items) |entry| {
            if (entry.kind == .message and (std.mem.eql(u8, entry.role, "user") or std.mem.eql(u8, entry.role, "assistant")))
                return false;
        }
        return true;
    }

    pub fn save(self: *Store, io: Io) !void {
        const path = self.path orelse return;
        if (!self.session.dirty) return;
        if (self.awaitingRpcConversation()) {
            try self.ensureCurrent(io);
            return;
        }
        if (!self.exists and self.defer_generated_title_only and self.session.name.len != 0 and
            self.session.entries.items.len == 0 and self.session.parent_session == null and self.session.tip_id == null)
        {
            // Keep the title and dirty state in memory. The first ordinary
            // transcript save still owns the exact same no-replace destination.
            try self.ensureCurrent(io);
            return;
        }
        if (self.exists) try self.ensureCurrent(io);
        self.session.saved_hash = try self.session.write(io, path, self.exists);
        self.session.dirty = false;
        self.exists = true;
        self.defer_generated_title_only = false;
        self.origin = .ordinary;
    }

    pub fn deinit(self: *Store) void {
        if (self.path) |p| self.session.gpa.free(p);
        self.session.deinit();
        self.* = undefined;
    }
};

test "saved threading admission stays with its exact complete listing" {
    const t = std.testing;
    const entries = [_]SessionInfo{
        .{ .path = "a", .id = "a", .name = "a" },
        .{ .path = "b", .id = "b", .name = "b" },
        .{ .path = "c", .id = "c", .name = "c" },
    };
    const listed: []const SessionInfo = entries[0..2];
    var hints: PickerParentHints = .{};
    defer hints.deinit(t.allocator);

    try t.expect(!hints.admitsThreadedRows(listed));
    hints.collected = .{ .address = @intFromPtr(listed.ptr), .len = listed.len };
    try t.expect(hints.admitsThreadedRows(listed));
    try t.expect(!hints.available()); // A complete list need not have parent edges.
    try t.expect(!hints.admitsThreadedRows(entries[1..3]));
    try t.expect(!hints.admitsThreadedRows(entries[0..1]));
    try t.expect(!hints.admitsThreadedRows(entries[0..0]));
    hints.complete = false;
    try t.expect(!hints.admitsThreadedRows(listed));
}

test "saved picker title rename refuses stale generations and keeps sibling bytes" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(t.io, &dir_buf)];

    var picked = try Store.open(a, t.io, dir, dir, .{ .session_id = "owned-picked" });
    defer picked.deinit();
    try picked.session.setName("duplicate title");
    const tip = try picked.session.appendMessage(null, "user", "fictional picked content", null, null);
    try picked.save(t.io);
    var sibling = try Store.open(a, t.io, dir, dir, .{ .session_id = "owned-sibling" });
    defer sibling.deinit();
    try sibling.session.setName("duplicate title");
    _ = try sibling.session.appendMessage(null, "user", "fictional sibling content", null, null);
    try sibling.save(t.io);
    const picked_before = try Session.readBytes(a, t.io, picked.path.?);
    defer a.free(picked_before);
    const sibling_before = try Session.readBytes(a, t.io, sibling.path.?);
    defer a.free(sibling_before);
    var hints: PickerParentHints = .{};
    defer hints.deinit(a);
    const rows = try listPickerSessions(a, t.io, dir, dir, &hints);
    defer freeSessions(a, rows);
    try t.expectEqual(@as(usize, 2), rows.len);
    const chosen = for (rows) |row| {
        if (std.mem.eql(u8, row.path, picked.path.?)) break row;
    } else return error.SelectedSessionNotFound;
    try t.expect(chosen.picker_title_stat != null);
    try t.expect((try Store.renameListedTitle(a, t.io, dir, dir, chosen, null, "  duplicate title ")) == null);
    try t.expectError(error.InvalidSessionName, Store.renameListedTitle(a, t.io, dir, dir, chosen, null, " "));
    const unchanged = try Session.readBytes(a, t.io, picked.path.?);
    defer a.free(unchanged);
    try t.expectEqualStrings(picked_before, unchanged);

    const changed = (try Store.renameListedTitle(a, t.io, dir, dir, chosen, null, "  committed title  ")).?;
    try t.expectEqualStrings("duplicate title", picked.session.name);
    var fresh = try Session.load(a, t.io, picked.path.?);
    defer fresh.deinit();
    try t.expectEqualStrings("committed title", fresh.name);
    try t.expectEqualStrings(tip, fresh.lastEntryId().?);
    try t.expectEqualStrings("fictional picked content", fresh.entry(tip).?.content);
    try t.expectError(error.SessionChanged, Store.renameListedTitle(a, t.io, dir, dir, chosen, null, "stale title"));

    const revision: PickerTitleRevision = .{ .title = "committed title", .digest = changed };
    const next = (try Store.renameListedTitle(a, t.io, dir, dir, chosen, revision, "revised title")).?;
    var independent = try Session.load(a, t.io, picked.path.?);
    defer independent.deinit();
    try t.expectEqualStrings("revised title", independent.name);
    _ = try independent.appendMessage(tip, "assistant", "separately written result", null, null);
    try independent.save(t.io, picked.path.?);
    const newer_fixture_bytes = try Session.readBytes(a, t.io, picked.path.?);
    defer a.free(newer_fixture_bytes);
    const stale: PickerTitleRevision = .{ .title = "revised title", .digest = next };
    try t.expectError(error.SessionChanged, Store.renameListedTitle(a, t.io, dir, dir, chosen, stale, "stale revision"));
    const retained = try Session.readBytes(a, t.io, picked.path.?);
    defer a.free(retained);
    try t.expectEqualStrings(newer_fixture_bytes, retained);
    const other = try Session.readBytes(a, t.io, sibling.path.?);
    defer a.free(other);
    try t.expectEqualStrings(sibling_before, other);
}

test "fork catalogue binds the exact selected header rather than its prefix" {
    const t = std.testing;
    const a = t.allocator;
    const prefix = "owned-catalogue-";
    const chosen =
        \\{"type":"header","id":"owned-catalogue-one","cwd":"fictional-project"}
        \\{"type":"message","id":"picked-row","parentId":null,"role":"user","content":"chosen transcript"}
    ;
    const same_prefix =
        \\{"type":"header","id":"owned-catalogue-two","cwd":"fictional-project"}
        \\{"type":"message","id":"other-row","parentId":null,"role":"user","content":"other transcript"}
    ;
    const unrelated =
        \\{"type":"header","id":"elsewhere","cwd":"fictional-project"}
        \\{"type":"message","id":"unrelated-row","parentId":null,"role":"user","content":"unrelated transcript"}
    ;

    var selected_header = try inspectJsonlHeader(a, chosen);
    defer selected_header.deinit();
    var exact = try Session.parseJsonl(a, chosen);
    defer exact.deinit();
    try requireForkCatalogueId(&exact, selected_header.id);
    try t.expectEqualStrings("chosen transcript", exact.entries.items[0].content);

    var other = try Session.parseJsonl(a, same_prefix);
    defer other.deinit();
    try t.expect(std.mem.startsWith(u8, selected_header.id, prefix));
    try t.expect(std.mem.startsWith(u8, other.id, prefix));
    try t.expectError(error.SessionChanged, requireForkCatalogueId(&other, selected_header.id));
    try t.expectEqualStrings("other transcript", other.entries.items[0].content);

    var separate = try Session.parseJsonl(a, unrelated);
    defer separate.deinit();
    try t.expectError(error.SessionChanged, requireForkCatalogueId(&separate, selected_header.id));
    try t.expectEqualStrings("unrelated transcript", separate.entries.items[0].content);
}

test "guarded no-save selection refuses a stale staged target without swapping or writing" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(t.io, &dir_buf)];

    var live = try Store.open(a, t.io, dir, dir, .{ .session_id = "guarded-source" });
    defer live.deinit();
    _ = try live.session.appendMessage(null, "user", "fictional source", null, null);
    try live.save(t.io);
    var writer = try Store.open(a, t.io, dir, dir, .{ .session_id = "guarded-target" });
    defer writer.deinit();
    const first = try writer.session.appendMessage(null, "user", "fictional target", null, null);
    try writer.save(t.io);

    var candidate = try Store.open(a, t.io, dir, dir, .{ .session_id = "guarded-target" });
    var owns_candidate = true;
    defer if (owns_candidate) candidate.deinit();
    try t.expect(candidate.exists);
    try live.requireGuardedSwitchSource();
    _ = try writer.session.appendMessage(first, "assistant", "new separately saved target", null, null);
    try writer.save(t.io);
    const old = try live.session.toJsonl(a);
    defer a.free(old);
    const target_bytes = try Session.readBytes(a, t.io, writer.path.?);
    defer a.free(target_bytes);

    if (live.adoptGuardedWithoutSave(t.io, candidate, true)) |swapped| {
        if (swapped) owns_candidate = false;
        return error.ExpectedStaleTargetRefusal;
    } else |err| {
        try t.expect(err == error.SessionChanged);
    }
    const after = try live.session.toJsonl(a);
    defer a.free(after);
    const source_bytes = try Session.readBytes(a, t.io, live.path.?);
    defer a.free(source_bytes);
    const target_after = try Session.readBytes(a, t.io, writer.path.?);
    defer a.free(target_after);
    try t.expectEqualStrings("guarded-source", live.session.id);
    try t.expectEqualStrings("m1", live.session.lastEntryId().?);
    try t.expectEqualStrings(old, after);
    try t.expectEqualStrings(old, source_bytes);
    try t.expectEqualStrings(target_bytes, target_after);
}

test "session save then load roundtrip" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    const tmp_path = path_buf[0..n];
    const session_path = try std.fs.path.join(gpa, &.{ tmp_path, "session.jsonl" });
    defer gpa.free(session_path);

    var s = try Session.init(gpa, "sess-1", tmp_path);
    defer s.deinit();
    try s.setName("test");

    const user_id = try s.appendMessage(null, "user", "hello", null, null);
    _ = try s.appendMessage(user_id, "assistant", "hi there", null, null);

    try s.save(io, session_path);

    var loaded = try Session.load(gpa, io, session_path);
    defer loaded.deinit();

    try std.testing.expectEqualStrings("sess-1", loaded.id);
    try std.testing.expectEqualStrings("test", loaded.name);
    try std.testing.expectEqual(@as(usize, 2), loaded.entries.items.len);
    try std.testing.expectEqualStrings("user", loaded.entries.items[0].role);
    try std.testing.expectEqualStrings("hello", loaded.entries.items[0].content);
    try std.testing.expectEqualStrings("assistant", loaded.entries.items[1].role);
    try std.testing.expectEqualStrings(user_id, loaded.entries.items[1].parent_id.?);
}

test "count the active branch without copying archived messages" {
    const t = std.testing;
    const a = t.allocator;
    var s = try Session.init(a, "counts", ".");
    defer s.deinit();
    try t.expectEqual(@as(usize, 0), try s.branchEntryCountAt(null));
    try t.expectError(error.UnknownEntry, s.branchEntryCountAt("missing"));
    const root = try s.appendMessage(null, "user", "first", null, null);
    const middle = try s.appendMessage(root, "assistant", "reply", null, null);
    const older = try s.appendMessage(middle, "user", "older branch", null, null);
    const live = try s.appendMessage(root, "assistant", "other branch", null, null);
    try t.expectEqual(@as(usize, 4), s.entries.items.len);
    try t.expectEqual(@as(usize, 2), try s.branchEntryCountAt(null));
    try t.expectEqual(@as(usize, 3), try s.branchEntryCountAt(older));
    try t.expectEqualStrings(live, s.lastEntryId().?);
    try s.setTip(older);
    const visible = try s.branchEntries(a);
    defer a.free(visible);
    try t.expectEqual(visible.len, try s.branchEntryCountAt(null));
}

test "session fork copies branch" {
    const gpa = std.testing.allocator;
    var s = try Session.init(gpa, "orig", "/tmp");
    defer s.deinit();
    const u = try s.appendMessage(null, "user", "hi", null, null);
    _ = try s.appendMessage(u, "assistant", "yo", null, null);

    var f = try s.fork(gpa, "forked");
    defer f.deinit();
    try std.testing.expectEqualStrings("forked", f.id);
    try std.testing.expectEqual(@as(usize, 2), f.entries.items.len);
    try std.testing.expectEqualStrings("hi", f.entries.items[0].content);
}

test "saved session header scans propagate canceled open stat and read" {
    const t = std.testing;
    const Fixture = struct {
        const Self = @This();
        const Fault = enum { open, stat, read };
        const directory = "in-memory-saved-headers";
        const project = "in-memory-project";
        const seeds = [_]struct { file_name: []const u8, header: []const u8 }{
            .{ .file_name = "before.jsonl", .header = "{\"type\":\"header\",\"id\":\"kept-before\",\"cwd\":\"in-memory-project\",\"name\":\"Earlier\"}\n" },
            .{ .file_name = "fault.jsonl", .header = "{\"type\":\"header\",\"id\":\"fault-row\",\"cwd\":\"in-memory-project\"}\n" },
            .{ .file_name = "after.jsonl", .header = "{\"type\":\"header\",\"id\":\"kept-after\",\"cwd\":\"in-memory-project\",\"name\":\"Later\"}\n" },
        };

        fault: Fault,
        canceled: bool,
        dir_token: u8 = 0,
        file_token: u8 = 0,
        dir_open: bool = false,
        dir_finished: bool = false,
        next_seed: usize = 0,
        opened: ?usize = null,
        opens: usize = 0,
        stats: usize = 0,
        reads: usize = 0,
        file_closes: usize = 0,
        dir_closes: usize = 0,
        invalid_close: bool = false,

        fn owner(userdata: ?*anyopaque) *Self {
            return @ptrCast(@alignCast(userdata.?));
        }

        // These tokens are recognized only by the fixture vtable.
        fn token(marker: *u8, comptime ordinal: comptime_int) Io.Dir.Handle {
            return switch (@typeInfo(Io.Dir.Handle)) {
                .pointer => @ptrCast(marker),
                .int => std.math.maxInt(Io.Dir.Handle) - ordinal,
                else => @compileError("unsupported directory handle for this fixture"),
            };
        }

        fn openDirectory(userdata: ?*anyopaque, _: Io.Dir, path: []const u8, options: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            const self = owner(userdata);
            if (self.dir_open or self.dir_closes != 0 or !options.iterate or
                !std.mem.eql(u8, path, directory)) return error.Unexpected;
            self.dir_open = true;
            return .{ .handle = token(&self.dir_token, 1) };
        }

        fn readDirectory(userdata: ?*anyopaque, reader: *Io.Dir.Reader, out: []Io.Dir.Entry) Io.Dir.Reader.Error!usize {
            const self = owner(userdata);
            if (!self.dir_open or self.opened != null or out.len != 1 or
                reader.dir.handle != token(&self.dir_token, 1)) return error.Unexpected;
            if (self.next_seed == seeds.len) {
                self.dir_finished = true;
                reader.state = .finished;
                return 0;
            }
            const slot = self.next_seed;
            self.next_seed += 1;
            reader.state = .reading;
            out[0] = .{ .name = seeds[slot].file_name, .kind = .file, .inode = @intCast(slot + 1) };
            return 1;
        }

        fn closeDirectory(userdata: ?*anyopaque, dirs: []const Io.Dir) void {
            const self = owner(userdata);
            if (!self.dir_open or self.opened != null or dirs.len != 1 or
                dirs[0].handle != token(&self.dir_token, 1)) self.invalid_close = true;
            self.dir_open = false;
            self.dir_closes += 1;
        }

        fn openFile(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            const self = owner(userdata);
            if (!self.dir_open or self.opened != null or self.next_seed == 0 or options.mode != .read_only or
                dir.handle != token(&self.dir_token, 1)) return error.Unexpected;
            const slot = self.next_seed - 1;
            if (!std.mem.eql(u8, path, seeds[slot].file_name)) return error.Unexpected;
            self.opens += 1;
            if (slot == 1 and self.fault == .open) {
                return if (self.canceled) error.Canceled else error.AccessDenied;
            }
            self.opened = slot;
            return .{ .handle = token(&self.file_token, 2), .flags = .{ .nonblocking = false } };
        }

        fn statFile(userdata: ?*anyopaque, file: Io.File) Io.File.StatError!Io.File.Stat {
            const self = owner(userdata);
            const slot = self.opened orelse return error.Unexpected;
            if (file.handle != token(&self.file_token, 2)) return error.Unexpected;
            self.stats += 1;
            if (slot == 1 and self.fault == .stat) {
                return if (self.canceled) error.Canceled else error.AccessDenied;
            }
            return .{
                .inode = @intCast(slot + 1),
                .nlink = 1,
                .size = @intCast(seeds[slot].header.len),
                .permissions = Io.File.Permissions.default_file,
                .kind = .file,
                .atime = null,
                .mtime = .{ .nanoseconds = @intCast(slot + 1) },
                .ctime = Io.Timestamp.zero,
                .block_size = 1,
            };
        }

        fn readFile(userdata: ?*anyopaque, file: Io.File, buffers: []const []u8, offset: u64) Io.File.ReadPositionalError!usize {
            const self = owner(userdata);
            const slot = self.opened orelse return error.Unexpected;
            if (file.handle != token(&self.file_token, 2) or buffers.len != 1) return error.Unexpected;
            const header = seeds[slot].header;
            self.reads += 1;
            if (offset == header.len) return 0;
            if (offset != 0 or buffers[0].len < header.len) return error.Unexpected;
            if (slot == 1 and self.fault == .read) {
                return if (self.canceled) error.Canceled else error.AccessDenied;
            }
            @memcpy(buffers[0][0..header.len], header);
            return header.len;
        }

        fn closeFile(userdata: ?*anyopaque, files: []const Io.File) void {
            const self = owner(userdata);
            if (self.opened == null or files.len != 1 or
                files[0].handle != token(&self.file_token, 2)) self.invalid_close = true;
            self.opened = null;
            self.file_closes += 1;
        }
    };

    var table = Io.failing.vtable.*;
    table.dirOpenDir = Fixture.openDirectory;
    table.dirRead = Fixture.readDirectory;
    table.dirClose = Fixture.closeDirectory;
    table.dirOpenFile = Fixture.openFile;
    table.fileStat = Fixture.statFile;
    table.fileReadPositional = Fixture.readFile;
    table.fileClose = Fixture.closeFile;

    for ([_]Fixture.Fault{ .open, .stat, .read }) |fault| {
        for ([_]bool{ true, false }) |canceled| {
            var fixture: Fixture = .{ .fault = fault, .canceled = canceled };
            const io: Io = .{ .userdata = &fixture, .vtable = &table };
            const result = listSessionsForCwd(t.allocator, io, Fixture.directory, Fixture.project);
            if (result) |rows| {
                defer freeSessions(t.allocator, rows);
                try t.expect(!canceled);
                try t.expectEqual(@as(usize, 2), rows.len);
                try t.expectEqualStrings("kept-after", rows[0].id);
                try t.expectEqualStrings("Later", rows[0].name);
                try t.expectEqualStrings("kept-before", rows[1].id);
                try t.expectEqualStrings("Earlier", rows[1].name);
            } else |err| {
                if (!canceled) return err;
                try t.expect(err == error.Canceled);
            }

            // Cancellation stops after a real eligible row, with no partial result.
            // Ordinary file errors still skip only the failed row and finish the scan.
            const good: usize = if (canceled) 1 else 2;
            const opened = good + @as(usize, if (fault == .open) 0 else 1);
            try t.expectEqual(!canceled, fixture.dir_finished);
            try t.expectEqual(good + 1, fixture.next_seed);
            try t.expectEqual(good + 1, fixture.opens);
            try t.expectEqual(opened, fixture.stats);
            try t.expectEqual(good * 2 + @as(usize, if (fault == .read) 1 else 0), fixture.reads);
            try t.expectEqual(opened, fixture.file_closes);
            try t.expectEqual(@as(usize, 1), fixture.dir_closes);
            try t.expect(!fixture.dir_open and fixture.opened == null and !fixture.invalid_close);
        }
    }
}

test "listSessions and mostRecentSessionPath" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    const dir = path_buf[0..n];

    var s = try Session.init(gpa, "list-me", dir);
    defer s.deinit();
    _ = try s.appendMessage(null, "user", "x", null, null);
    const path = try newSessionPath(gpa, dir, "list-me");
    defer gpa.free(path);
    try s.save(io, path);

    const listed = try listSessions(gpa, io, dir);
    defer {
        for (listed) |*info| {
            var mut = info.*;
            mut.deinit(gpa);
        }
        gpa.free(listed);
    }
    try std.testing.expect(listed.len >= 1);
    try std.testing.expectEqualStrings("list-me", listed[0].id);

    const recent = try mostRecentSessionPath(gpa, io, dir);
    defer if (recent) |r| gpa.free(r);
    try std.testing.expect(recent != null);
    try std.testing.expect(std.mem.indexOf(u8, recent.?, "list-me") != null);
}

test "shared directories: project discovery is checked again when loading a selection" {
    const t = std.testing;
    const gpa = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    var other = try Session.init(gpa, "other", "Project");
    defer other.deinit();
    const path = try newSessionPath(gpa, dir, "other");
    defer gpa.free(path);
    _ = try other.appendMessage(null, "user", "outside", null, null);
    try other.save(io, path);
    const rows = try listSessionsForCwd(gpa, io, dir, "project");
    defer freeSessions(gpa, rows);
    try t.expectEqual(0, rows.len);
    try t.expectError(error.SessionChanged, Store.open(gpa, io, "project", dir, .{ .source = path, .project_only = true }));
    var current = try Store.open(gpa, io, "project", dir, .{ .latest = true, .persist = false });
    defer current.deinit();
    try t.expectError(error.SessionChanged, current.resumeListed(io, path, "project"));
    try t.expectEqual(0, current.session.entries.items.len);
    try t.expect(!sameProject(".", "project"));
    if (@import("builtin").os.tag == .windows) try t.expect(sameProject("d:/repo", "D:\\repo"));
}

test "confirmed startup title checks the original source ID before adopting a Store" {
    const t = std.testing;
    const gpa = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = path_buf[0..try tmp.dir.realPath(io, &path_buf)];

    const selected_path = try newSessionPath(gpa, dir, "selected-path");
    defer gpa.free(selected_path);
    const other_path = try newSessionPath(gpa, dir, "another-path");
    defer gpa.free(other_path);
    const shared_title = "Shared fictional title";
    for ([_][]const u8{ selected_path, other_path }, [_][]const u8{ "loaded-native", "confirmed-native" }) |path, id| {
        var stored = try Session.init(gpa, id, dir);
        defer stored.deinit();
        try stored.setName(shared_title);
        _ = try stored.appendMessage(null, "user", "fictional saved text", null, null);
        try stored.save(io, path);
    }
    const selected_before = try Session.readBytes(gpa, io, selected_path);
    defer gpa.free(selected_before);
    const other_before = try Session.readBytes(gpa, io, other_path);
    defer gpa.free(other_before);

    var opts: Store.Selection = .{
        .source = selected_path,
        .require_existing = true,
        .project_only = true,
        .expected_source_id = "confirmed-native",
    };
    // The claimed original ID exists at another path with the same title.
    // Do not substitute that path or mutate the now-different archive.
    try t.expectError(error.SessionChanged, Store.open(gpa, io, dir, dir, opts));

    opts.expected_source_id = "loaded-native";
    var matched = try Store.open(gpa, io, dir, dir, opts);
    defer matched.deinit();
    try t.expect(matched.exists);
    try t.expectEqualStrings(selected_path, matched.path.?);
    try t.expectEqualStrings("loaded-native", matched.session.id);
    try t.expectEqualStrings(shared_title, matched.session.name);
    try t.expectEqualStrings("m1", matched.session.lastEntryId().?);
    try t.expect(!matched.session.dirty);

    const pi_filename = "selected-pi-source.jsonl";
    const pi_path = try std.fs.path.join(gpa, &.{ dir, pi_filename });
    defer gpa.free(pi_path);
    const quoted_dir = try std.json.Stringify.valueAlloc(gpa, dir, .{});
    defer gpa.free(quoted_dir);
    const pi_source = try std.mem.concat(gpa, u8, &.{
        "{\"type\":\"session\",\"version\":3,\"id\":\"confirmed-pi\",\"cwd\":",
        quoted_dir,
        "}\n",
        "{\"type\":\"message\",\"id\":\"user-turn\",\"parentId\":null,\"message\":{\"role\":\"user\",\"content\":\"fictional Pi text\"}}\n",
    });
    defer gpa.free(pi_source);
    {
        const file = try tmp.dir.createFile(io, pi_filename, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, pi_source);
    }

    opts.source = pi_path;
    try t.expectError(error.SessionChanged, Store.open(gpa, io, dir, dir, opts));
    opts.expected_source_id = "confirmed-pi";
    var derived = try Store.open(gpa, io, dir, dir, opts);
    defer derived.deinit();
    try t.expect(!derived.exists);
    try t.expect(!std.mem.eql(u8, "confirmed-pi", derived.session.id));
    try t.expect(!std.mem.eql(u8, pi_path, derived.path.?));
    try t.expectEqualStrings(pi_path, derived.session.parent_session.?);

    for ([_][]const u8{ selected_path, other_path, pi_path }, [_][]const u8{ selected_before, other_before, pi_source }) |path, expected| {
        const actual = try Session.readBytes(gpa, io, path);
        defer gpa.free(actual);
        try t.expectEqualStrings(expected, actual);
    }
    const listing = try tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer listing.close(io);
    var it = listing.iterate();
    var file_count: usize = 0;
    while (try it.next(io)) |entry| {
        try t.expect(entry.kind == .file);
        file_count += 1;
    }
    try t.expectEqual(@as(usize, 3), file_count);
}

test "sessions move their save destination without mutating history" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var store = try Store.open(gpa, io, dir, dir, .{ .latest = true });
    defer store.deinit();
    const original = try gpa.dupe(u8, store.path.?);
    defer gpa.free(original);
    _ = try store.session.appendMessage(null, "user", "hello", null, null);
    _ = try store.session.appendMessage("m1", "assistant", "a", null, null);
    _ = try store.session.appendMessage("m1", "assistant", "b", null, null);
    try store.session.setTip("m2");
    try std.testing.expectEqualStrings("a", store.session.lastAssistantText().?);
    try store.save(io);
    const initial = try tmp.dir.readFileAlloc(io, original, gpa, .limited(4096));
    defer gpa.free(initial);
    try store.switchTo(io, .{ .branch = "m2" });
    try std.testing.expectEqual(@as(usize, 2), store.session.entries.items.len);
    _ = try store.session.appendMessage("m2", "user", "follow up", null, null);
    try store.save(io);
    try std.testing.expect(!std.mem.eql(u8, store.path.?, original));
    try store.switchTo(io, .{ .fresh = dir });
    try store.session.setName("brand new");
    try store.save(io);
    const after = try tmp.dir.readFileAlloc(io, original, gpa, .limited(4096));
    defer gpa.free(after);
    try std.testing.expectEqualStrings(initial, after);
    try store.resumeSession(io, original);
    try std.testing.expectEqualStrings("m2", store.session.lastEntryId().?);
    const all = try listSessions(gpa, io, dir);
    defer freeSessions(gpa, all);
    try std.testing.expectEqual(@as(usize, 3), all.len);
}

test "session selector handles big histories, ambiguous prefixes, and external edits" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var a = try Session.init(gpa, "prefix-A", dir);
    defer a.deinit();
    var b = try Session.init(gpa, "prefix-B", dir);
    defer b.deinit();
    const bytes = try gpa.alloc(u8, 96 * 1024);
    defer gpa.free(bytes);
    @memset(bytes, 'x');
    _ = try b.appendMessage(null, "user", bytes, null, null);
    _ = try b.appendMessage("m1", "assistant", "second", null, null);
    try b.setLabel("m1", "old name", null);
    const path_a = try newSessionPath(gpa, dir, "first");
    defer gpa.free(path_a);
    const path_b = try newSessionPath(gpa, dir, "second");
    defer gpa.free(path_b);
    try a.save(io, path_a);
    try b.save(io, path_b);
    try std.testing.expectError(error.AmbiguousSession, resolvePath(gpa, io, dir, "prefix"));
    var state = try Store.open(gpa, io, dir, dir, .{ .source = "prefix-B" });
    defer state.deinit();
    try std.testing.expectEqualStrings(path_b, state.path.?);
    try state.session.setName("thread one");
    try b.setName("thread two");
    try b.save(io, path_b);
    try std.testing.expectError(error.SessionChanged, state.save(io));
    try std.testing.expectError(error.SessionChanged, state.rename(io, "renamed"));
    try std.testing.expectEqualStrings("thread one", state.session.name);
    try std.testing.expectError(error.SessionChanged, state.switchTo(io, .{ .fresh = dir }));
    try std.testing.expectEqualStrings(path_b, state.path.?);
    try std.testing.expectError(error.SessionChanged, state.bookmark(io, "m1", "new name"));
    try std.testing.expectError(error.SessionChanged, state.selectLeaf(io, "m1"));
    try std.testing.expectEqualStrings("old name", state.session.entry("m1").?.label.?);
    try std.testing.expectEqualStrings("m2", state.session.lastEntryId().?);
    var on_disk = try Session.load(gpa, io, path_b);
    defer on_disk.deinit();
    try std.testing.expectEqualStrings("thread two", on_disk.name);
}

test "fork and active clone refuse a stale file without changing the visible session" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var store = try Store.open(a, io, dir, dir, .{ .session_id = "parent" });
    defer store.deinit();
    try store.session.setName("original title");
    _ = try store.session.appendMessage(null, "user", "/literal old question", null, null);
    _ = try store.session.appendMessage("m1", "assistant", "reply", null, null);
    try store.save(io);

    const source = try a.dupe(u8, store.path.?);
    defer a.free(source);
    var other = try Session.load(a, io, source);
    defer other.deinit();
    try other.setName("externally saved title");
    try other.save(io, source);
    const external = try Session.readBytes(a, io, source);
    defer a.free(external);

    try std.testing.expectError(error.ExpectedUserEntry, store.forkBefore(io, a, "m2"));
    try std.testing.expectError(error.UnknownEntry, store.forkBefore(io, a, "missing"));
    try std.testing.expectError(error.SessionChanged, store.forkBefore(io, a, "m1"));
    try std.testing.expectError(error.SessionChanged, store.switchTo(io, .clone_active));
    try std.testing.expectEqualStrings(source, store.path.?);
    try std.testing.expectEqualStrings("original title", store.session.name);
    try std.testing.expectEqualStrings("m2", store.session.lastEntryId().?);
    const old_only = try listSessions(a, io, dir);
    defer freeSessions(a, old_only);
    try std.testing.expectEqual(@as(usize, 1), old_only.len);

    try store.resumeSession(io, source);
    const draft = try store.forkBefore(io, a, "m1");
    defer a.free(draft);
    try std.testing.expectEqualStrings("/literal old question", draft);
    try std.testing.expectEqualStrings("externally saved title", store.session.name);
    try std.testing.expectEqualStrings(source, store.session.parent_session.?);
    try std.testing.expect(store.session.lastEntryId() == null);
    try std.testing.expectEqual(@as(usize, 0), store.session.entries.items.len);
    const source_after = try Session.readBytes(a, io, source);
    defer a.free(source_after);
    try std.testing.expectEqualStrings(external, source_after);
}

test "caller-byte Pi archive admits the exact byte limit and refuses one byte over" {
    const t = std.testing;
    const a = t.allocator;
    const prefix = "{\"type\":\"session\",\"version\":3,\"id\":\"byte-boundary\",\"cwd\":\".\"}\n" ++
        "{\"type\":\"message\",\"id\":\"chosen\",\"parentId\":null,\"message\":{\"role\":\"user\",\"content\":\"one row\"}}\n";
    const limit: usize = Session.max_session_bytes;
    try t.expectEqual(@as(usize, 33_554_432), limit);
    try t.expectEqual(@as(usize, 157), prefix.len);

    const supplied = try a.alloc(u8, limit + 1);
    defer a.free(supplied);
    @memset(supplied, ' ');
    @memcpy(supplied[0..prefix.len], prefix);

    const view: Session.ArchiveView = .{ .leaf = "chosen" };
    var refuse_allocation = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    try t.expectError(error.SessionTooLarge, Session.parseArchive(refuse_allocation.allocator(), supplied, view));
    try t.expect(!refuse_allocation.has_induced_failure);
    try t.expectEqual(@as(usize, 0), refuse_allocation.alloc_index);

    // The same fully initialized bytes with one padding byte removed fit.
    var selected = try Session.parseArchive(a, supplied[0..limit], view);
    defer selected.deinit();
    try t.expect(selected.foreign_source and !selected.dirty);
    try t.expectEqual(@as(usize, 1), selected.entries.items.len);
    try t.expectEqualStrings("chosen", selected.lastEntryId().?);
    try t.expectEqualStrings("one row", selected.entries.items[0].content);
}

test "parser rejects corrupt trees and recovers legacy missing sequence" {
    const gpa = std.testing.allocator;
    const header = "{\"type\":\"header\",\"id\":\"test\",\"cwd\":\".\"}\n";
    const line = "{\"type\":\"message\",\"id\":\"m8\",\"parentId\":null,\"role\":\"user\",\"content\":\"ok\"}\n";
    try std.testing.expectError(error.InvalidSession, Session.parseJsonl(gpa, header ++ header));
    try std.testing.expectError(error.InvalidSession, Session.parseJsonl(gpa, header ++ line ++ line));
    try std.testing.expectError(error.InvalidSession, Session.parseJsonl(gpa, header ++
        \\{"type":"message","id":"a","parentId":"a","role":"user","content":"cycle"}
    ));
    try std.testing.expectError(error.InvalidSession, Session.parseJsonl(gpa,
        \\{"type":"header","id":"a","cwd":".","next_seq":-1}
    ));
    try std.testing.expectError(error.InvalidSession, Session.parseJsonl(gpa,
        \\{"type":"header","id":"a","cwd":".","tipId":"absent"}
    ));
    var s = try Session.parseJsonl(gpa, header ++ line);
    defer s.deinit();
    try std.testing.expectEqualStrings("m9", try s.appendMessage("m8", "assistant", "ok", null, null));
    try std.testing.expectError(error.InvalidSession, s.appendMessage("missing", "user", "bad", null, null));
    try std.testing.expectEqual(@as(u64, 10), s.next_seq);
}

test "session allocation failures leave reusable state and release partial clones" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn exercise(gpa: std.mem.Allocator) !void {
            var s = try Session.init(gpa, "owned", "cwd");
            defer s.deinit();
            _ = try s.appendMessage(null, "assistant", "one", null, "[]");
            _ = try s.appendMessage("m1", "tool", "two", "id", null);
            try s.setTip(s.tip_id.?);
            try s.setName("new name");
            try s.setName(s.name);
            var copy = try s.fork(gpa, "copy");
            defer copy.deinit();
            var branch = try s.forkThrough(gpa, "branch", "m2");
            defer branch.deinit();
        }
    }.exercise, .{});
}

test "original usage append and fork allocation failures leave the selected branch intact" {
    const t = std.testing;
    const Exercise = struct {
        fn unchanged(owner: *const Session, expected: Session.OriginalUsageEvidence, rows: usize, sequence: u64, tip: []const u8, dirty: bool) !void {
            try t.expectEqual(rows, owner.entries.items.len);
            try t.expectEqual(sequence, owner.next_seq);
            try t.expectEqual(dirty, owner.dirty);
            try t.expectEqualStrings(tip, owner.lastEntryId().?);
            try t.expectEqualDeep(expected, try owner.originalActiveUsageEvidence());
        }

        fn run(gpa: std.mem.Allocator) !void {
            var owner = try Session.init(gpa, "allocation-owner", ".");
            defer owner.deinit();
            _ = try owner.appendMessage(null, "user", "owned root", null, null);
            owner.dirty = false;
            const empty = try owner.originalActiveUsageEvidence();
            const answer = owner.append(.{
                .id = "",
                .parent_id = "m1",
                .role = "assistant",
                .content = "admitted assistant",
                .usage = .{ .input = 9, .output = 1 },
            }) catch |err| {
                if (err == error.OutOfMemory) {
                    try unchanged(&owner, empty, 1, 2, "m1", false);
                    try t.expect(owner.entry("m2") == null and owner.original_usage.nodes.items.len == 0);
                    try t.expectEqual(@as(usize, 0), owner.original_usage.anchors.count());
                }
                return err;
            };
            try t.expectEqualStrings("m2", answer);
            const receipt = try owner.originalActiveUsageEvidence();
            try t.expect(receipt.lineage_complete and receipt.by_kind.assistant == 1);
            try t.expectEqual(@as(?u64, 9), receipt.recorded.input.subtotal.tokens);
            try t.expectEqual(@as(usize, 1), owner.original_usage.nodes.items.len);
            try t.expectEqual(@as(usize, 1), owner.original_usage.anchors.count());

            var whole = owner.fork(gpa, "whole-child") catch |err| {
                if (err == error.OutOfMemory) try unchanged(&owner, receipt, 2, 3, "m2", true);
                return err;
            };
            defer whole.deinit();
            var narrow = owner.forkThrough(gpa, "narrow-child", "m2") catch |err| {
                if (err == error.OutOfMemory) try unchanged(&owner, receipt, 2, 3, "m2", true);
                return err;
            };
            defer narrow.deinit();
            try t.expectEqualDeep(receipt, try whole.originalActiveUsageEvidence());
            try t.expectEqualDeep(receipt, try narrow.originalActiveUsageEvidence());
            try unchanged(&owner, receipt, 2, 3, "m2", true);
        }
    };
    try t.checkAllAllocationFailures(t.allocator, Exercise.run, .{});
}

test "original usage projection allocation failures preserve the admitted active frontier" {
    const t = std.testing;
    const Exercise = struct {
        fn run(gpa: std.mem.Allocator) !void {
            const raw =
                \\{"type":"session","version":3,"id":"staged-allocation","cwd":"."}
                \\{"type":"message","id":"u0","parentId":null,"message":{"role":"user","content":"first"}}
                \\{"type":"message","id":"u1","parentId":"u0","message":{"role":"user","content":"second"}}
                \\{"type":"message","id":"answer","parentId":"u1","message":{"role":"assistant","content":"answer","usage":{"input":9,"output":1}}}
                \\{"type":"usage","id":"tail","parentId":"answer","usage":{"input":7,"output":0}}
            ;
            var owner = try Session.parseArchive(gpa, raw, .{ .leaf = "tail" });
            defer owner.deinit();
            const prior = try owner.originalActiveUsageEvidence();
            const answer = try owner.originalBranchUsageEvidence(.{ .entry = "answer" });
            try t.expect(prior.lineage_complete and prior.by_kind.usage == 1);
            try t.expectEqual(@as(?u64, 16), prior.recorded.input.subtotal.tokens);
            try t.expectEqual(@as(?u64, 9), answer.recorded.input.subtotal.tokens);
            const sequence = owner.next_seq;
            const projected = @import("compaction.zig").compactWithResult(&owner, .{ .keep_recent = 1 }, 16) catch |err| {
                if (err == error.OutOfMemory) {
                    try t.expect(!owner.dirty);
                    try t.expectEqual(@as(usize, 3), owner.entries.items.len);
                    try t.expectEqual(sequence, owner.next_seq);
                    try t.expectEqualStrings("answer", owner.lastEntryId().?);
                    try t.expectEqualDeep(prior, try owner.originalActiveUsageEvidence());
                    try t.expectEqualDeep(answer, try owner.originalBranchUsageEvidence(.{ .entry = "answer" }));
                }
                return err;
            };
            try t.expect(projected != null);
            try t.expectEqualDeep(prior, try owner.originalActiveUsageEvidence());
            try t.expectEqualDeep(answer, try owner.originalBranchUsageEvidence(.{ .entry = "answer" }));
        }
    };
    try t.checkAllAllocationFailures(t.allocator, Exercise.run, .{});
}

test "parent-session metadata survives local save and compaction, invalid updates are atomic" {
    const gpa = std.testing.allocator;
    var sess = try Session.init(gpa, "leaf", ".");
    defer sess.deinit();
    try sess.setParent("missing-parent.jsonl");
    try std.testing.expectError(error.InvalidParentSession, sess.setParent("\x00bad"));
    for (0..10) |i| _ = try sess.appendMessage(sess.lastEntryId(), if (i % 2 == 0) "user" else "assistant", "sample", null, null);
    try @import("compaction.zig").compact(&sess, .{});
    const text = try sess.toJsonl(gpa);
    defer gpa.free(text);
    var restored = try Session.parseJsonl(gpa, text);
    defer restored.deinit();
    try std.testing.expectEqualStrings("missing-parent.jsonl", restored.parent_session.?);
}

test "session IDs are portable ASCII labels, not path fragments" {
    for ([_][]const u8{ "a", "my-id.17_z", "foo.jsonl", "CON", "1" }) |id| try validateSessionId(id);
    for ([_][]const u8{ "", ".a", "a.", "-id", "a_", "../x", "a\\b", "bad name", "x" ** 129 }) |id| try std.testing.expectError(error.InvalidSessionId, validateSessionId(id));
}

test "rejected queued input restores the chosen leaf without erasing completed work" {
    const a = std.testing.allocator;
    var s = try Session.init(a, "undo", "cwd");
    defer s.deinit();
    _ = try s.appendMessage(null, "user", "first", null, null);
    _ = try s.appendMessage("m1", "assistant", "done", null, null);
    _ = try s.appendMessage("m1", "assistant", "sibling", null, null);
    try s.setTip("m2");
    s.dirty = false;
    const mark = s.beforeInput();
    _ = try s.appendMessage(s.lastEntryId(), "user", "unavailable", null, null);
    _ = try s.appendMessage(s.lastEntryId(), "user", "also unavailable", null, null);
    s.discardRejectedInput(mark);
    try std.testing.expect(!s.dirty and s.entry("m4") == null and s.entry("m5") == null);
    try std.testing.expectEqualStrings("m2", s.lastEntryId().?);
    try std.testing.expectEqualStrings("sibling", s.entry("m3").?.content);
    _ = try s.appendMessage(s.lastEntryId(), "user", "accepted", null, null);
    _ = try s.appendMessage(s.lastEntryId(), "assistant", "done", null, null);
    s.discardRejectedInput(mark);
    try std.testing.expectEqualStrings("m7", s.lastEntryId().?);
}

test "labels survive native reload and forks without mutating tip or message counts" {
    const a = std.testing.allocator;
    var s = try Session.init(a, "labels", ".");
    defer s.deinit();
    const first = try s.appendMessage(null, "user", "q", null, null);
    _ = try s.appendMessage(first, "assistant", "a", null, null);
    try s.setLabel(first, "review ★", "2026-01-02T13:00:10.123Z");
    try s.setLabel(first, s.entry(first).?.label, "2026-01-02T13:00:10.123Z");
    try std.testing.expectError(error.UnknownEntry, s.setLabel("missing", "x", null));
    for ([_][]const u8{ " ", "x" ** 257, "\x1b[2J", "line\nbreak", "\u{202e}abc" }) |name| {
        try std.testing.expectError(error.InvalidLabel, s.setLabel(first, name, null));
    }
    const raw = try s.toJsonl(a);
    defer a.free(raw);
    var copy = try Session.parseJsonl(a, raw);
    defer copy.deinit();
    try std.testing.expectEqualStrings("m2", copy.lastEntryId().?);
    try std.testing.expectEqual(2, copy.entries.items.len);
    try std.testing.expectEqualStrings("2026-01-02T13:00:10.123Z", &copy.entry(first).?.label_stamp.?);
    var branch = try copy.forkThrough(a, "branch", first);
    defer branch.deinit();
    try copy.setLabel(first, null, null);
    try std.testing.expect(copy.entry(first).?.label == null);
    try std.testing.expectEqualStrings("review ★", branch.entry(first).?.label.?);
}

test "failed fork destination and stale compaction leave active state intact" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var store = try Store.open(a, io, dir, dir, .{});
    defer store.deinit();
    for (0..14) |i| _ = try store.session.appendMessage(store.session.lastEntryId(), if (i % 2 == 0) "user" else "assistant", "text", null, null);
    try store.save(io);
    const original = try a.dupe(u8, store.path.?);
    defer a.free(original);
    store.dir = original; // A regular file cannot contain our new session.
    if (store.switchTo(io, .{ .branch = "m5" })) |_| return error.MissingDestinationError else |_| {}
    store.dir = dir;
    try std.testing.expectEqualStrings(original, store.path.?);
    try std.testing.expectEqualStrings("m14", store.session.lastEntryId().?);
    try std.testing.expect(store.exists and !store.session.dirty);
    var other = try Session.load(a, io, original);
    defer other.deinit();
    try other.setName("external change");
    try other.save(io, original);
    try std.testing.expectError(error.SessionChanged, @import("compaction.zig").compactStored(&store, io, .{}, 200));
    try std.testing.expectEqualStrings("m14", store.session.lastEntryId().?);
    try std.testing.expectEqual(@as(usize, 14), store.session.entries.items.len);
    try std.testing.expect(!store.session.dirty);
    try store.resumeSession(io, original);
    try std.testing.expectEqualStrings("external change", store.session.name);
    try std.testing.expect((try @import("compaction.zig").compactStored(&store, io, .{}, 200)) != null);
    var persisted = try Session.load(a, io, original);
    defer persisted.deinit();
    try std.testing.expectEqualStrings(store.session.lastEntryId().?, persisted.lastEntryId().?);
}

test "canonical ISO entry metadata rejects impossible dates and control bytes" {
    for ([_][]const u8{ "2023-02-29T00:00:00.000Z", "2024-01-01T24:00:00.000Z", "2024-11-31T11:00:00.000Z", "2024-01-01T00:00:00.00\"Z" }) |text| try std.testing.expect(isoTimestamp(text) == null);
    try std.testing.expect(isoTimestamp("2024-02-29T23:59:59.999Z") != null);
}

test "last assistant reply follows the active branch and respects empty normal stops" {
    var s = try Session.init(std.testing.allocator, "test", ".");
    defer s.deinit();
    const old = try s.appendMessage(null, "assistant", "  previous \n", null, null);
    const truncated = try s.append(.{ .id = "", .parent_id = old, .role = "assistant", .content = "  ", .stop_reason = .length });
    try std.testing.expectEqualStrings("previous", s.lastAssistantText().?);
    _ = try s.appendMessage(truncated, "assistant", "\t", null, null);
    try std.testing.expect(s.lastAssistantText() == null);
    try s.setTip(old);
    try std.testing.expectEqualStrings("previous", s.lastAssistantText().?);
}

test "empty active roots survive rejected prompts and cloning; legacy omitted tips still select last" {
    const t = std.testing;
    const a = t.allocator;
    const rows =
        \\{"type":"header","id":"s","cwd":".","tipId":{"emptyRoot":true}}
        \\{"type":"message","id":"a","parentId":null,"role":"user","content":"previous"}
    ;
    var s = try Session.parseJsonl(a, rows);
    defer s.deinit();
    try t.expect(s.lastEntryId() == null);
    const mark = s.beforeInput();
    _ = try s.appendMessage(s.lastEntryId(), "user", "declined", null, null);
    s.discardRejectedInput(mark);
    try t.expect(s.lastEntryId() == null and !s.dirty);
    var clone = try s.fork(a, "independent");
    defer clone.deinit();
    try t.expect(clone.lastEntryId() == null);
    const raw = try clone.toJsonl(a);
    defer a.free(raw);
    var graph = try jsonlTree(a, raw);
    defer graph.deinit();
    try t.expect(graph.tip == null and graph.entries.len == 1 and !graph.entries[0].active);
    var restored = try Session.parseJsonl(a, raw);
    defer restored.deinit();
    try t.expect(restored.lastEntryId() == null and restored.entry("a") != null);
    try s.setTip("a");
    try t.expect(clone.lastEntryId() == null);
    const tail = rows[std.mem.indexOfScalar(u8, rows, '\n').?..];
    for ([_][]const u8{ "", ",\"tipId\":null", ",\"tipId\":\"a\"" }) |selection| {
        const old = try std.mem.concat(a, u8, &.{ "{\"type\":\"header\",\"id\":\"s\",\"cwd\":\".\"", selection, "}", tail });
        defer a.free(old);
        var legacy = try Session.parseJsonl(a, old);
        defer legacy.deinit();
        try t.expectEqualStrings("a", legacy.lastEntryId().?);
        var topology = try jsonlTree(a, old);
        defer topology.deinit();
        try t.expect(topology.entries[0].active);
    }
}

test "session numeric usage evidence keeps original receipts and refuses an oversized scan" {
    const t = std.testing;
    const rows = [_]SessionEntry{
        .{ .id = "a", .parent_id = null, .role = "assistant", .content = "", .usage = .{ .input = 12, .output = 7, .cacheRead = 3, .reasoning = 0 } },
        .{ .id = "b", .parent_id = "a", .role = "assistant", .content = "" },
        .{ .id = "c", .parent_id = "b", .role = "tool", .content = "", .usage = .{ .input = 2, .output = 1, .cacheWrite = 4, .cacheWrite1h = 2 } },
        .{ .id = "d", .parent_id = "c", .role = "tool", .content = "" },
        .{ .id = "e", .parent_id = "d", .role = "assistant", .content = "", .kind = .replay, .usage = .{ .input = 99 } },
        .{ .id = "f", .parent_id = "e", .role = "assistant", .content = "", .kind = .summary, .usage = .{ .input = 99 } },
        .{ .id = "g", .parent_id = "f", .role = "user", .content = "", .usage = .{ .input = 99 } },
    };
    const result = try Session.projectUsageEvidence(&rows);
    try t.expectEqual(@as(usize, 3), result.eligible_entries);
    try t.expectEqual(@as(usize, 2), result.usage_entries);
    try t.expectEqualDeep(usage_evidence.Reading{ .source = .observed, .tokens = 14 }, result.input.subtotal);
    try t.expectEqualDeep(usage_evidence.Reading{ .source = .observed, .tokens = 8 }, result.output.subtotal);
    try t.expectEqualDeep(usage_evidence.Reading{ .source = .observed, .tokens = 0 }, result.reasoning.subtotal);
    try t.expectEqualDeep(usage_evidence.Reading{ .source = .observed, .tokens = 2 }, result.cache_write_1h.subtotal);
    try t.expectEqual(@as(usize, 1), result.cache_read.ambiguous_zero_entries);
    try t.expect(!result.input.complete and !result.reasoning.complete);
    const excessive = try t.allocator.alloc(SessionEntry, usage_evidence.max_entries + 1);
    defer t.allocator.free(excessive);
    // The extent is rejected before reading any entry.
    try t.expectError(error.UsageEvidenceTooManyEntries, Session.projectUsageEvidence(excessive));
}

test "active usage evidence follows only the selected stored ancestry" {
    const t = std.testing;
    const a = t.allocator;
    var stored = try Session.init(a, "active-evidence", ".");
    defer stored.deinit();
    const shared = try stored.append(.{ .id = "", .parent_id = null, .role = "assistant", .content = "", .usage = .{ .input = 2, .output = 3, .reasoning = 0 } });
    const missing = try stored.appendMessage(shared, "assistant", "", null, null);
    const chosen = try stored.append(.{ .id = "", .parent_id = missing, .role = "tool", .content = "", .usage = .{ .input = 5, .output = 1, .cacheWrite = 3, .cacheWrite1h = 2 } });
    const sibling = try stored.append(.{ .id = "", .parent_id = shared, .role = "assistant", .content = "", .usage = .{ .input = 31 } });
    try stored.setTip(chosen);
    stored.dirty = false;
    const before = try stored.toJsonl(a);
    defer a.free(before);
    const original_next = stored.next_seq;

    const selected = try stored.activeUsageEvidence();
    try t.expectEqual(@as(usize, 3), selected.eligible_entries);
    try t.expectEqual(@as(usize, 2), selected.usage_entries);
    try t.expectEqual(@as(?u64, 7), selected.input.subtotal.tokens);
    try t.expectEqual(@as(?u64, 4), selected.output.subtotal.tokens);
    try t.expectEqualDeep(usage_evidence.Reading{ .source = .observed, .tokens = 0 }, selected.reasoning.subtotal);
    try t.expectEqual(@as(?u64, 2), selected.cache_write_1h.subtotal.tokens);
    try t.expect(!selected.input.complete and !stored.dirty);
    try t.expectEqual(original_next, stored.next_seq);
    const after = try stored.toJsonl(a);
    defer a.free(after);
    try t.expectEqualStrings(before, after);

    const all = try stored.usageEvidence();
    try t.expectEqual(@as(usize, 4), all.eligible_entries);
    try t.expectEqual(@as(?u64, 38), all.input.subtotal.tokens);
    try stored.setTip(sibling);
    try t.expectEqual(@as(?u64, 33), (try stored.activeUsageEvidence()).input.subtotal.tokens);
    try t.expectEqualDeep(all, try stored.usageEvidence());
}

test "active usage evidence respects an explicit empty root over retained receipts" {
    const t = std.testing;
    const a = t.allocator;
    var empty = try Session.init(a, "new-evidence", ".");
    defer empty.deinit();
    const no_usage = try empty.activeUsageEvidence();
    try t.expectEqual(@as(usize, 0), no_usage.eligible_entries);
    try t.expectEqual(.unavailable, no_usage.input.subtotal.source);
    const raw =
        \\{"type":"header","id":"fixture-empty-usage","cwd":".","tipId":{"emptyRoot":true}}
        \\{"type":"message","id":"old","parentId":null,"role":"assistant","content":"","usage":{"input":9,"output":2}}
    ;
    var retained = try Session.parseJsonl(a, raw);
    defer retained.deinit();
    try t.expect(retained.lastEntryId() == null and retained.entry("old") != null and !retained.dirty);
    try t.expectEqualDeep(no_usage, try retained.activeUsageEvidence());
    try t.expectEqual(@as(?u64, 9), (try retained.usageEvidence()).input.subtotal.tokens);
    try t.expect(retained.lastEntryId() == null and !retained.dirty);
    try retained.setTip("old");
    try t.expectEqual(@as(?u64, 9), (try retained.activeUsageEvidence()).input.subtotal.tokens);
}

test "active usage evidence excludes real compacted summaries and replay copies" {
    const t = std.testing;
    const a = t.allocator;
    var stored = try Session.init(a, "compact-evidence", ".");
    defer stored.deinit();
    const first = try stored.appendMessage(null, "user", "first", null, null);
    const earlier = try stored.append(.{ .id = "", .parent_id = first, .role = "assistant", .content = "earlier", .usage = .{ .input = 7 } });
    const second = try stored.appendMessage(earlier, "user", "second", null, null);
    _ = try stored.append(.{ .id = "", .parent_id = second, .role = "assistant", .content = "later", .usage = .{ .input = 9 } });
    const historical_tip = try a.dupe(u8, stored.lastEntryId().?);
    defer a.free(historical_tip);
    try @import("compaction.zig").compact(&stored, .{ .keep_recent = 2 });
    {
        const branch = try stored.branchEntries(a);
        defer a.free(branch);
        try t.expectEqual(@as(usize, 3), branch.len);
        try t.expectEqual(.summary, branch[0].kind);
        try t.expectEqual(.replay, branch[1].kind);
        try t.expectEqual(.replay, branch[2].kind);
        try t.expect(branch[2].usage == null);
    }
    // Even a stale typed value attached to this in-memory replay is not
    // an original receipt. The native compactor actually clears that value.
    stored.entries.items[stored.entries.items.len - 1].usage = .{ .input = 99 };
    try t.expectEqual(@as(usize, 0), (try stored.activeUsageEvidence()).eligible_entries);
    _ = try stored.append(.{ .id = "", .parent_id = stored.lastEntryId(), .role = "assistant", .content = "fresh", .usage = .{ .input = 3 } });
    const projected = try stored.activeUsageEvidence();
    try t.expectEqual(@as(usize, 1), projected.eligible_entries);
    try t.expectEqual(@as(?u64, 3), projected.input.subtotal.tokens);
    try t.expectEqual(@as(?u64, 19), (try stored.usageEvidence()).input.subtotal.tokens);
    try stored.setTip(historical_tip);
    try t.expectEqual(@as(?u64, 16), (try stored.activeUsageEvidence()).input.subtotal.tokens);
}

test "active usage evidence refuses corrupt links and overflow without changing state" {
    const t = std.testing;
    const a = t.allocator;
    var stored = try Session.init(a, "refuse-active-usage", ".");
    defer stored.deinit();
    const root = try stored.append(.{ .id = "", .parent_id = null, .role = "assistant", .content = "", .usage = .{ .input = 1 } });
    const large = try stored.append(.{ .id = "", .parent_id = root, .role = "assistant", .content = "", .usage = .{ .input = std.math.maxInt(u64) } });
    const small = try stored.append(.{ .id = "", .parent_id = root, .role = "assistant", .content = "", .usage = .{ .input = 2 } });
    try t.expectEqual(@as(?u64, 3), (try stored.activeUsageEvidence()).input.subtotal.tokens);
    try t.expectError(error.UsageEvidenceOverflow, stored.usageEvidence());
    {
        const row = &stored.entries.items[2];
        const original_parent = row.parent_id;
        defer {
            row.parent_id = original_parent;
        }
        row.parent_id = "missing";
        try t.expectError(error.InvalidSession, stored.activeUsageEvidence());
        row.parent_id = row.id;
        try t.expectError(error.InvalidSession, stored.activeUsageEvidence());
    }
    {
        const map_slot = stored.index.getPtr(small).?;
        const original_slot = map_slot.*;
        defer {
            map_slot.* = original_slot;
        }
        map_slot.* = stored.entries.items.len;
        try t.expectError(error.InvalidSession, stored.activeUsageEvidence());
        map_slot.* = 0;
        try t.expectError(error.InvalidSession, stored.activeUsageEvidence());
    }
    try t.expectEqualStrings(small, stored.lastEntryId().?);
    try t.expectEqual(@as(?u64, 3), (try stored.activeUsageEvidence()).input.subtotal.tokens);
    try stored.setTip(large);
    stored.dirty = false;
    const before = try stored.toJsonl(a);
    defer a.free(before);
    const original_next = stored.next_seq;
    try t.expectError(error.UsageEvidenceOverflow, stored.activeUsageEvidence());
    const after = try stored.toJsonl(a);
    defer a.free(after);
    try t.expectEqualStrings(before, after);
    try t.expect(!stored.dirty and stored.next_seq == original_next);
}

test "active usage evidence keeps the loaded row bound even on a short selection" {
    const t = std.testing;
    var stored = try Session.init(t.allocator, "active-evidence-bound", ".");
    defer stored.deinit();
    const chosen = try stored.append(.{ .id = "", .parent_id = null, .role = "assistant", .content = "", .usage = .{ .input = 5 } });
    for (1..usage_evidence.max_entries) |_| _ = try stored.appendMessage(null, "user", "", null, null);
    try stored.setTip(chosen);
    try t.expectEqual(@as(usize, usage_evidence.max_entries), stored.entries.items.len);
    try t.expectEqual(@as(?u64, 5), (try stored.activeUsageEvidence()).input.subtotal.tokens);
    _ = try stored.appendMessage(null, "user", "", null, null);
    try stored.setTip(chosen);
    stored.dirty = false;
    try t.expectError(error.UsageEvidenceTooManyEntries, stored.activeUsageEvidence());
    try t.expectEqualStrings(chosen, stored.lastEntryId().?);
    try t.expect(!stored.dirty);
}
