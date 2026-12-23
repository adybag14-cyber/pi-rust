//! Pi v3 exchange (active branch by default, whole tree only on request). This is a new archive, never an in-place
//! rewrite of the source. No provider-private continuations are serialized.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ai = @import("../ai/root.zig");
const session = @import("../agent/session.zig");
fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub const Block = struct {
    type: []const u8,
    text: ?[]const u8 = null,
    id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    arguments: ?Value = null,
};

pub const Message = struct {
    role: []const u8,
    content: []const Block,
    timestamp: ?i64,
    durationMs: ?f64 = null,
    api: ?[]const u8 = null,
    model: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    usage: ?ai.Usage,
    piZigUsageKnown: ?bool = null,
    piZigContextReset: ?bool = null,
    customType: ?[]const u8 = null,
    display: ?bool = null,
    piZigCostKnown: ?bool = null,
    piZigTimestampKnown: ?bool = null,
    stopReason: ?[]const u8 = null,
    toolCallId: ?[]const u8 = null,
    toolName: ?[]const u8 = null,
    isError: ?bool = null,

    pub fn from(arena: Allocator, e: *const session.SessionEntry) !Message {
        return build(arena, e, false);
    }

    /// Used when an event client keeps a message across a native projection.
    /// Copy only the public fields. In particular never retain a provider
    /// continuation or an original opaque archive envelope.
    pub fn fromOwned(arena: Allocator, e: *const session.SessionEntry) !Message {
        return build(arena, e, true);
    }

    fn copyOptional(arena: Allocator, bytes: ?[]const u8, own: bool) !?[]const u8 {
        const value = bytes orelse return null;
        return if (own) try arena.dupe(u8, value) else value;
    }

    fn build(arena: Allocator, e: *const session.SessionEntry, own: bool) !Message {
        var blocks: std.ArrayList(Block) = .empty;
        if (e.content.len != 0 or e.tool_calls_json == null) {
            try blocks.append(arena, .{ .type = "text", .text = try copyOptional(arena, e.content, own) });
        }
        if (e.tool_calls_json) |raw| {
            // Nested JSON strings may borrow bytes from the tool bundle.
            const source = if (own) try arena.dupe(u8, raw) else raw;
            for (try ai.wire.uses(arena, source)) |call| {
                try blocks.append(arena, .{ .type = "toolCall", .id = call.id, .name = call.function.name, .arguments = try ai.wire.arguments(arena, call.function.arguments) });
            }
        }
        const tool = eq(e.role, "tool");
        return .{
            .role = if (tool) "toolResult" else (try copyOptional(arena, e.role, own)).?,
            .customType = if (eq(e.role, "custom")) try copyOptional(arena, e.custom_type orelse "pi-zig:legacy", own) else null,
            .display = if (eq(e.role, "custom")) e.display else null,
            .content = blocks.items,
            .toolCallId = try copyOptional(arena, e.tool_call_id, own),
            .toolName = try copyOptional(arena, e.tool_name, own),
            .isError = if (tool) e.is_error else null,
            .timestamp = e.timestamp_ms,
            .durationMs = e.duration_ms,
            .api = try copyOptional(arena, e.api, own),
            .model = try copyOptional(arena, e.model, own),
            .provider = try copyOptional(arena, e.provider, own),
            .usage = e.usage,
            .piZigContextReset = if (e.context_reset or e.kind == .summary) true else null,
            .stopReason = if (e.stopReason()) |reason| @tagName(reason) else null,
        };
    }
};

test "owned RPC message survives replacement and never copies a continuation" {
    const a = std.testing.allocator;
    var events = std.heap.ArenaAllocator.init(a);
    defer events.deinit();
    const message = blk: {
        var source = try session.Session.init(a, "message-copy", ".");
        defer source.deinit();
        const id = try source.append(.{
            .id = "",
            .parent_id = null,
            .role = "assistant",
            .content = "Original text",
            .tool_calls_json = "[{\"id\":\"read-a\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"example.txt\\\"}\"}}]",
            .api = "fixture-api",
            .provider = "fixture-provider",
            .model = "fixture-model",
            .continuation = "DO NOT EXPOSE",
        });
        const original = source.entry(id).?;
        const snapshot = try Message.fromOwned(events.allocator(), original);
        try std.testing.expect(snapshot.content[0].text.?.ptr != original.content.ptr);
        try std.testing.expect(snapshot.model.?.ptr != original.model.?.ptr);
        break :blk snapshot;
    };
    try std.testing.expectEqualStrings("Original text", message.content[0].text.?);
    try std.testing.expectEqualStrings("read-a", message.content[1].id.?);
    try std.testing.expectEqualStrings("example.txt", message.content[1].arguments.?.object.get("path").?.string);
    try std.testing.expectEqualStrings("fixture-model", message.model.?);
    const serialized = try std.json.Stringify.valueAlloc(events.allocator(), message, .{});
    try std.testing.expect(std.mem.indexOf(u8, serialized, "DO NOT EXPOSE") == null);
}

pub const iso = session.iso;

const max_archive_bytes = 32 * 1024 * 1024;

fn line(out: *Io.Writer.Allocating, value: anytype) !void {
    try lineWithLimit(out, value, max_archive_bytes);
}

fn lineWithLimit(out: *Io.Writer.Allocating, value: anytype, limit: usize) !void {
    const used = out.written().len;
    if (used >= limit) return error.SessionTooLarge;

    // These archive records are already formed. Count their exact escaped
    // representation without growing the output, including the final LF.
    const options: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
    var counting: Io.Writer.Discarding = .init(&.{});
    try std.json.Stringify.value(value, options, &counting.writer);
    if (counting.fullCount() >= @as(u64, @intCast(limit - used))) return error.SessionTooLarge;

    try std.json.Stringify.value(value, options, &out.writer);
    try out.writer.writeByte('\n');
}

test "archive JSON line reserves the exact escaped bytes and newline before writing" {
    const t = std.testing;
    const value: []const u8 = "a\"\n";
    const expected = "\"a\\\"\\n\"\n";
    var output: Io.Writer.Allocating = .init(t.allocator);
    defer output.deinit();

    const prefix = "prefix";
    try output.writer.writeAll(prefix);
    try t.expectError(error.SessionTooLarge, lineWithLimit(&output, value, prefix.len + expected.len - 1));
    try t.expectEqualStrings(prefix, output.written());
    try lineWithLimit(&output, value, prefix.len + expected.len);
    try t.expectEqualStrings(prefix ++ expected, output.written());
    try t.expectError(error.SessionTooLarge, lineWithLimit(&output, value, prefix.len + expected.len));
    try t.expectEqualStrings(prefix ++ expected, output.written());
}

fn nullable(id: ?[]const u8) Value {
    return if (id) |v| .{ .string = v } else .null;
}

const ActiveView = enum { ordinary, omit_hidden_custom, require_unprojected, named_legacy_failure };

pub fn render(gpa: Allocator, sess: *const session.Session, now: i64) ![]u8 {
    return renderAt(gpa, sess, now, null, .ordinary);
}

/// Pure strict export of an exact native ancestry. The caller supplies the
/// intact source and owns the returned bytes; no file or clock is accessed.
pub fn renderUnprojectedBranch(gpa: Allocator, sess: *const session.Session, now: i64, entry_id: []const u8) ![]u8 {
    return renderAt(gpa, sess, now, entry_id, .require_unprojected);
}

/// The CLI has already chosen the exact branch and required redirected
/// stdout. Serialize fully before the first byte leaves the process.
pub fn writeActiveStdout(gpa: Allocator, io: Io, sess: *const session.Session, omit_hidden_custom: bool) !void {
    return writeActiveStdoutView(gpa, io, sess, null, if (omit_hidden_custom) .omit_hidden_custom else .ordinary);
}

pub fn writeUnprojectedActiveStdout(gpa: Allocator, io: Io, sess: *const session.Session) !void {
    return writeActiveStdoutView(gpa, io, sess, null, .require_unprojected);
}

/// Check the exact stored ancestry before creating any detached branch view.
pub fn writeUnprojectedBranchStdout(gpa: Allocator, io: Io, sess: *const session.Session, entry_id: []const u8) !void {
    return writeActiveStdoutView(gpa, io, sess, entry_id, .require_unprojected);
}

fn writeActiveStdoutView(gpa: Allocator, io: Io, sess: *const session.Session, from: ?[]const u8, view: ActiveView) !void {
    const bytes = try renderAt(gpa, sess, @intCast(Io.Timestamp.now(io, .real).toMilliseconds()), from, view);
    defer gpa.free(bytes);
    try Io.File.stdout().writeStreamingAll(io, bytes);
}

fn renderAt(gpa: Allocator, sess: *const session.Session, now: i64, from: ?[]const u8, view: ActiveView) ![]u8 {
    // Foreign and detached branch views may have erased projection markers.
    // The optional ID is looked up on this still-intact native tree.
    if (view == .require_unprojected and sess.foreign_source)
        return error.UnprojectedNativeArchiveRequired;

    const active = try sess.branchEntriesAt(gpa, from);
    defer gpa.free(active);
    if (view == .require_unprojected) {
        for (active) |entry| {
            if (entry.kind != .message or entry.context_reset) return error.ActiveArchiveRequiresProjection;
        }
    }
    const exported_tip: ?[]const u8 = if (active.len == 0) null else active[active.len - 1].id;
    return renderEntries(gpa, sess, now, active, exported_tip, false, view == .omit_hidden_custom, view == .named_legacy_failure);
}

/// All native branches, including private inactive messages. Never use for
/// default exports. A native compaction projection duplicates retained turns;
/// do not emit it as a second set of original model calls in another client.
pub fn renderTree(gpa: Allocator, sess: *const session.Session, now: i64) ![]u8 {
    if (sess.foreign_source) return error.ReadOnlyImport;
    // Pi chooses its last row as active. Do not misrepresent an explicit
    // empty root as a selection of an old, potentially private branch.
    if (sess.entries.items.len != 0 and sess.lastEntryId() == null) return error.NoActiveMessage;
    const all = try gpa.alloc(*const session.SessionEntry, sess.entries.items.len);
    defer gpa.free(all);
    for (sess.entries.items, all) |*entry, *dest| {
        if (entry.kind != .message) return error.TreeRequiresProjection;
        dest.* = entry;
    }
    return renderEntries(gpa, sess, now, all, sess.lastEntryId(), true, false, false);
}

const FallbackStamp = struct {
    now: i64,
    bytes: [24]u8 = undefined,
    ready: bool = false,

    fn remember(self: *FallbackStamp, stamp: []const u8) void {
        self.bytes = stamp[0..24].*;
        self.ready = true;
    }

    fn get(self: *FallbackStamp, scratch: Allocator) ![]const u8 {
        // Leave the formatter's first allocation in the same scratch
        // lifetime; the inline copy survives all later per-row resets.
        if (!self.ready) self.remember(try iso(scratch, self.now));
        return &self.bytes;
    }
};

fn renderEntries(
    gpa: Allocator,
    sess: *const session.Session,
    now: i64,
    active: []const *const session.SessionEntry,
    exported_tip: ?[]const u8,
    tree: bool,
    omit_hidden_custom: bool,
    named_legacy_failure: bool,
) ![]u8 {
    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const recorded_start: ?i64 = for (active) |entry| {
        if (!omit_hidden_custom or !entry.hiddenCustom()) break entry.timestamp_ms;
    } else null;
    const stamp = try iso(gpa, recorded_start orelse now);
    defer gpa.free(stamp);
    var fallback: FallbackStamp = .{ .now = now };
    if (recorded_start == null) fallback.remember(stamp);
    try line(&out, .{ .type = "session", .version = @as(usize, 3), .id = sess.id, .cwd = sess.cwd, .timestamp = stamp });
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var retained_tip: ?[]const u8 = null;
    for (active) |entry| {
        if (omit_hidden_custom and entry.hiddenCustom()) continue;
        defer _ = scratch.reset(.retain_capacity);
        var message = try Message.from(a, entry);
        const timestamp_missing = message.timestamp == null;
        if (timestamp_missing) {
            message.timestamp = now;
            message.piZigTimestampKnown = false;
        }
        if (eq(message.role, "assistant")) {
            if (named_legacy_failure and entry.kind == .message and entry.stop_reason == null and
                entry.is_error and entry.tool_calls_json == null)
            {
                message.stopReason = "error";
            }
            message.api = message.api orelse "unknown";
            message.model = message.model orelse "unknown";
            message.provider = message.provider orelse "unknown";
            // Pi v3 requires a numeric usage/cost object for assistants.
            // Zero-filled placeholders carry explicit unknown markers so a
            // native round trip never upgrades an estimate to measured usage.
            if (message.usage == null) {
                message.piZigUsageKnown = false;
                message.usage = ai.Usage{};
            }
            if (message.usage.?.cost == null) {
                message.piZigCostKnown = false;
                message.usage.?.cost = .{};
            }
        } else if (eq(message.role, "toolResult")) {
            if (message.toolCallId == null or message.toolName == null) return error.IncompleteToolMetadata;
        } else if (!eq(message.role, "user") and !eq(message.role, "custom")) return error.UnsupportedMessageRole;
        try line(&out, .{
            .type = "message",
            .id = entry.id,
            .parentId = nullable(if (omit_hidden_custom) retained_tip else entry.parent_id),
            .timestamp = if (entry.source_stamp) |*stamp_value|
                stamp_value[0..]
            else if (timestamp_missing)
                try fallback.get(a)
            else
                try iso(a, message.timestamp.?),
            .message = message,
        });
        if (omit_hidden_custom) retained_tip = entry.id;
    }
    // Metadata follows the retained tip. Never emit a label for an omitted
    // entry, and do not leave a message or metadata parent pointing to it.
    var parent = if (omit_hidden_custom) retained_tip else exported_tip;
    var label_counter: usize = 0;
    for (active) |entry| {
        if (omit_hidden_custom and entry.hiddenCustom()) continue;
        const label = entry.label orelse continue;
        const id = while (true) {
            const candidate = try std.fmt.allocPrint(gpa, "pi-zig-label-{d}", .{label_counter});
            label_counter += 1;
            if (sess.entry(candidate) == null) break candidate;
            gpa.free(candidate);
        };
        defer gpa.free(id);
        try line(&out, .{
            .type = "label",
            .id = id,
            .targetId = entry.id,
            .parentId = nullable(parent),
            .label = label,
            .timestamp = if (entry.label_stamp) |*label_stamp| label_stamp[0..] else try fallback.get(a),
        });
        // The per-message arena is kept alive through all metadata records.
        parent = try a.dupe(u8, id);
    }
    // Pi's last row determines its active tip. Preserve selection even when
    // a newer sibling is present and there is no label or session name.
    if (sess.name.len != 0 or (tree and active.len > 0)) {
        var counter: usize = 0;
        var buf: [64]u8 = undefined;
        const id = while (true) : (counter += 1) {
            const candidate = try std.fmt.bufPrint(&buf, "pi-zig-info-{d}", .{counter});
            if (sess.entry(candidate) == null) break candidate;
        };
        try line(&out, .{ .type = "session_info", .id = id, .parentId = nullable(parent), .name = sess.name, .timestamp = try fallback.get(a) });
    }
    return out.toOwnedSlice();
}

pub fn writeFile(gpa: Allocator, io: Io, sess: *const session.Session, path: []const u8) !void {
    try writeFileAt(gpa, io, sess, path, null, .ordinary);
}

/// The explicitly named file exchange preserves known legacy assistant failure.
pub fn writeNamedActiveFile(gpa: Allocator, io: Io, sess: *const session.Session, path: []const u8) !void {
    try writeFileAt(gpa, io, sess, path, null, .named_legacy_failure);
}

pub fn writeUnprojectedActiveFile(gpa: Allocator, io: Io, sess: *const session.Session, path: []const u8) !void {
    try writeFileAt(gpa, io, sess, path, null, .require_unprojected);
}

pub fn writeUnprojectedBranchFile(gpa: Allocator, io: Io, sess: *const session.Session, path: []const u8, entry_id: []const u8) !void {
    try writeFileAt(gpa, io, sess, path, entry_id, .require_unprojected);
}

/// Project the named ancestry, including its own labels, without selecting it
/// or replacing an existing file.
pub fn writeBranchFile(gpa: Allocator, io: Io, sess: *const session.Session, path: []const u8, entry_id: []const u8) !void {
    try writeFileAt(gpa, io, sess, path, entry_id, .ordinary);
}

/// Omit hidden custom entries and their labels from one ancestry only.
/// Ordinary messages, tool details and session metadata are not redacted.
pub fn writeFileOmittingHiddenCustom(gpa: Allocator, io: Io, sess: *const session.Session, path: []const u8, from: ?[]const u8) !void {
    try writeFileAt(gpa, io, sess, path, from, .omit_hidden_custom);
}

fn writeFileAt(gpa: Allocator, io: Io, sess: *const session.Session, path: []const u8, from: ?[]const u8, view: ActiveView) !void {
    if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".jsonl")) return error.ExpectedJsonlPath;
    const bytes = try renderAt(gpa, sess, @intCast(Io.Timestamp.now(io, .real).toMilliseconds()), from, view);
    defer gpa.free(bytes);
    try publish(io, path, bytes);
}

pub const Destination = enum { native, pi_v3 };

/// Explicit bidirectional, provider-free conversion. Source is read-only and
/// output must not exist; a failed projection never publishes a partial file.
pub fn convertTree(gpa: Allocator, io: Io, input: []const u8, output: []const u8) !Destination {
    if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(output), ".jsonl")) return error.ExpectedJsonlPath;
    var loaded = try session.Session.loadTree(gpa, io, input);
    defer loaded.deinit();
    if (loaded.foreign_source) {
        var copy = try loaded.fork(gpa, loaded.id);
        defer copy.deinit();
        try copy.backup(io, output);
        return .native;
    }
    const bytes = try renderTree(gpa, &loaded, @intCast(Io.Timestamp.now(io, .real).toMilliseconds()));
    defer gpa.free(bytes);
    try publish(io, output, bytes);
    return .pi_v3;
}

pub const MigrationInfo = struct {
    original_version: u8,
    entries: usize,
};

/// Validate only the caller's explicitly named local file. If a destination
/// is specified, publish a new file atomically without replacing anything.
pub fn migrateCopy(gpa: Allocator, io: Io, input: []const u8, output: ?[]const u8) !MigrationInfo {
    return migrateNamed(gpa, io, input, output, false);
}

pub fn validateNamedMigration(gpa: Allocator, io: Io, input: []const u8) !MigrationInfo {
    return migrateNamed(gpa, io, input, null, true);
}

fn migrateNamed(gpa: Allocator, io: Io, input: []const u8, output: ?[]const u8, allow_marker: bool) !MigrationInfo {
    if (output) |path| {
        if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".jsonl")) return error.ExpectedJsonlPath;
    }
    const dir = Io.Dir.cwd();
    const entry = try dir.statFile(io, input, .{ .follow_symlinks = false });
    if (entry.kind != .file) return error.ExpectedMigrationFile;
    if (entry.size > session.Session.max_session_bytes) return error.SessionTooLarge;
    var file = try dir.openFile(io, input, .{ .allow_directory = false, .follow_symlinks = false });
    defer file.close(io);
    // Zig 0.16 Threaded Windows opens a no-follow handle asynchronously
    // but reports nonblocking=false. Match the actual handle mode so the
    // positional reader waits for pending I/O instead of panicking.
    if (@import("builtin").os.tag == .windows) file.flags.nonblocking = true;
    if ((try file.stat(io)).kind != .file) return error.ExpectedMigrationFile;

    var buffer: [4096]u8 = undefined;
    var rdr = file.reader(io, &buffer);
    const raw = rdr.interface.allocRemaining(gpa, .limited(session.Session.max_session_bytes + 1)) catch |err| switch (err) {
        error.StreamTooLong => return error.SessionTooLarge,
        else => return err,
    };
    defer {
        std.crypto.secureZero(u8, raw);
        gpa.free(raw);
    }
    if (output == null) {
        const marker = "\xEF\xBB\xBF";
        const input_bytes = if (allow_marker and std.mem.startsWith(u8, raw, marker)) blk: {
            if (raw.len > session.Session.max_session_bytes) return error.SessionTooLarge;
            break :blk raw[marker.len..];
        } else raw;
        const checked = try @import("../agent/session_migration.zig").validate(gpa, input_bytes);
        return .{ .original_version = checked.original_version, .entries = checked.entries };
    }
    var copy = try @import("../agent/session_migration.zig").migrate(gpa, raw);
    defer copy.deinit();
    if (output) |path| try publish(io, path, copy.bytes);
    return .{ .original_version = copy.original_version, .entries = copy.entries };
}

fn publish(io: Io, path: []const u8, bytes: []const u8) !void {
    var file = try Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = false, .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600) });
    defer file.deinit(io);
    try file.file.writePositionalAll(io, bytes, 0);
    try file.file.sync(io);
    try file.link(io);
}

test "archive active branch, model metadata, millisecond timestamps and unknown costs" {
    const a = std.testing.allocator;
    var sess = try session.Session.init(a, "example", "cwd");
    defer sess.deinit();
    try sess.setName("round trip");
    const head = try sess.append(.{ .id = "", .parent_id = null, .role = "user", .content = "visible", .timestamp_ms = 1709164800012 });
    _ = try sess.appendMessage(head, "assistant", "exclude this", null, null);
    _ = try sess.append(.{ .id = "", .parent_id = head, .role = "assistant", .content = "included", .provider = "mock", .model = "test", .api = "mock", .continuation = "never archive" });
    const data = try render(a, &sess, 1709164801234);
    defer a.free(data);
    try std.testing.expect(std.mem.indexOf(u8, data, "2024-02-29T00:00:00.012Z") != null);
    try std.testing.expect(std.mem.indexOf(u8, data, "exclude this") == null);
    try std.testing.expect(std.mem.indexOf(u8, data, "never archive") == null);
    var back = try session.Session.parseJsonl(a, data);
    defer back.deinit();
    try std.testing.expectEqualStrings("round trip", back.name);
    try std.testing.expectEqualStrings("included", back.lastAssistantText().?);
    try std.testing.expectEqualStrings("test", back.entries.items[1].model.?);
    try std.testing.expect(back.entries.items[1].usage == null);
    try std.testing.expect(back.entries.items[1].timestamp_ms == null);
}

test "Pi archive reuses only the caller fallback stamp across row resets" {
    const t = std.testing;
    const a = t.allocator;
    const recorded_ms: i64 = 1_709_164_800_012;
    const fallback_ms: i64 = 1_709_164_801_234;
    const source_ms: i64 = 1_709_164_800_013;
    const recorded = "2024-02-29T00:00:00.012Z";
    const supplied = "2024-02-29T00:00:01.234Z";
    const source_stamp = "2024-02-29T00:00:00.013Z";
    const label_stamp = "2024-02-29T00:00:00.014Z";

    const Witness = struct {
        const Row = struct { kind: []const u8, stamp: []const u8, placeholder: ?i64 = null };

        fn check(allocator: Allocator, raw: []const u8, rows: []const Row) !void {
            var lines = std.mem.splitScalar(u8, raw, '\n');
            for (rows) |row| {
                const bytes = lines.next() orelse return error.MissingFixtureArchiveRow;
                const document = try std.json.parseFromSlice(Value, allocator, bytes, .{});
                defer document.deinit();
                try std.testing.expect(document.value == .object);
                const kind = document.value.object.get("type").?;
                const timestamp = document.value.object.get("timestamp").?;
                try std.testing.expect(kind == .string and timestamp == .string);
                try std.testing.expectEqualStrings(row.kind, kind.string);
                try std.testing.expectEqualStrings(row.stamp, timestamp.string);
                if (eq(row.kind, "message")) {
                    const message = document.value.object.get("message").?;
                    try std.testing.expect(message == .object);
                    if (row.placeholder) |expected| {
                        const known = message.object.get("piZigTimestampKnown").?;
                        const millis = message.object.get("timestamp").?;
                        try std.testing.expect(known == .bool and !known.bool and millis == .integer);
                        try std.testing.expectEqual(expected, millis.integer);
                    } else {
                        try std.testing.expect(!message.object.contains("piZigTimestampKnown"));
                    }
                }
            }
            try std.testing.expectEqualStrings("", lines.next() orelse return error.ExpectedArchiveLineEnd);
            try std.testing.expect(lines.next() == null);
        }
    };

    var many = try session.Session.init(a, "fallback-stamp-fixture", ".");
    defer many.deinit();
    try many.setName("Owned archive fixture");
    const root = try many.append(.{ .id = "", .parent_id = null, .role = "user", .content = "recorded", .timestamp_ms = recorded_ms });
    const first = try many.append(.{ .id = "", .parent_id = root, .role = "user", .content = "first", .label = "Label one" });
    const next = try many.append(.{ .id = "", .parent_id = first, .role = "user", .content = "second", .label = "Label two" });
    _ = try many.append(.{
        .id = "",
        .parent_id = next,
        .role = "user",
        .content = "raw stamp",
        .timestamp_ms = source_ms,
        .source_stamp = source_stamp[0..24].*,
        .label = "Stored label",
        .label_stamp = label_stamp[0..24].*,
    });
    const bytes = try render(a, &many, fallback_ms);
    defer a.free(bytes);
    try Witness.check(a, bytes, &.{
        .{ .kind = "session", .stamp = recorded },
        .{ .kind = "message", .stamp = recorded },
        .{ .kind = "message", .stamp = supplied, .placeholder = fallback_ms },
        .{ .kind = "message", .stamp = supplied, .placeholder = fallback_ms },
        .{ .kind = "message", .stamp = source_stamp },
        .{ .kind = "label", .stamp = supplied },
        .{ .kind = "label", .stamp = supplied },
        .{ .kind = "label", .stamp = label_stamp },
        .{ .kind = "session_info", .stamp = supplied },
    });
    try t.expectError(error.InvalidTimestamp, render(a, &many, -1));

    var exact = try session.Session.init(a, "no-fallback-stamp-fixture", ".");
    defer exact.deinit();
    _ = try exact.append(.{
        .id = "",
        .parent_id = null,
        .role = "user",
        .content = "from exact stamp",
        .timestamp_ms = source_ms,
        .source_stamp = source_stamp[0..24].*,
        .label = "Stored label",
        .label_stamp = label_stamp[0..24].*,
    });
    const untouched = try render(a, &exact, -1);
    defer a.free(untouched);
    try Witness.check(a, untouched, &.{
        .{ .kind = "session", .stamp = source_stamp },
        .{ .kind = "message", .stamp = source_stamp },
        .{ .kind = "label", .stamp = label_stamp },
    });
}

test "explicit Pi tree retains a nonterminal selection and checks projection boundaries" {
    const t = std.testing;
    var s = try session.Session.init(t.allocator, "demo", ".");
    defer s.deinit();
    const root = try s.appendMessage(null, "user", "hello", null, null);
    _ = try s.appendMessage(root, "assistant", "one", null, null);
    _ = try s.appendMessage(root, "assistant", "two", null, null);
    try s.setTip(root);
    const rendered = try renderTree(t.allocator, &s, 1709164801234);
    defer t.allocator.free(rendered);
    var back = try @import("../agent/pi_session.zig").projectTree(t.allocator, rendered);
    defer back.deinit();
    try t.expectEqual(3, back.entries.items.len);
    try t.expectEqualStrings("m1", back.lastEntryId().?);
    try t.expectEqualStrings("m1", back.entries.items[2].parent_id.?);
    _ = try s.append(.{ .id = "", .parent_id = null, .kind = .summary, .role = "user", .content = "projection" });
    try t.expectError(error.TreeRequiresProjection, renderTree(t.allocator, &s, 1709164801234));
}
