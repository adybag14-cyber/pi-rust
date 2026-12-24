//! Pi v3 exchange (active branch by default, whole tree only on request).
//! Ordinary exports and imports do not replace the source. Explicit schema
//! migration is separate from a transcript projection or provider context.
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

const migration_chunk = 32 * 1024;
const migration_separators = if (@import("builtin").os.tag == .windows) "/\\" else "/";
const max_migration_parents = 64;

fn migrationComponent(name: []const u8) bool {
    if (name.len == 0 or name.len > 255 or !std.unicode.utf8ValidateSlice(name) or
        eq(name, ".") or eq(name, "..") or name[name.len - 1] == '.' or name[name.len - 1] == ' ') return false;
    for (name) |ch| if (ch < 0x20 or ch == 0x7f or std.mem.indexOfScalar(u8, "/\\:<>\"|?*", ch) != null) return false;
    const stem = std.mem.trimEnd(u8, name[0 .. std.mem.indexOfScalar(u8, name, '.') orelse name.len], " ");
    for ([_][]const u8{ "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$" }) |reserved| {
        if (std.ascii.eqlIgnoreCase(stem, reserved)) return false;
    }
    if (stem.len == 4 and std.ascii.isDigit(stem[3]) and
        (std.ascii.eqlIgnoreCase(stem[0..3], "COM") or std.ascii.eqlIgnoreCase(stem[0..3], "LPT"))) return false;
    return true;
}

fn migrationLeaf(name: []const u8, suffix: []const u8) bool {
    return name.len > suffix.len and std.ascii.endsWithIgnoreCase(name, suffix) and migrationComponent(name);
}

const MigrationPath = struct { root: []const u8, rest: []const u8, leaf: []const u8 };

fn localMigrationPath(path: []const u8) !MigrationPath {
    if (path.len == 0 or !std.unicode.utf8ValidateSlice(path) or
        path.len > 4096 or std.mem.startsWith(u8, path, "\\\\") or std.mem.startsWith(u8, path, "//")) return error.InvalidMigrationPath;
    var root: []const u8 = ".";
    var start: usize = 0;
    if (comptime @import("builtin").os.tag == .windows) {
        if (std.mem.indexOfScalar(u8, migration_separators, path[0]) != null) return error.InvalidMigrationPath;
        if (std.mem.indexOfScalar(u8, path, ':')) |colon| {
            if (colon != 1 or !std.ascii.isAlphabetic(path[0]) or path.len < 3 or
                std.mem.indexOfScalar(u8, migration_separators, path[2]) == null or
                std.mem.indexOfScalar(u8, path[2..], ':') != null) return error.InvalidMigrationPath;
            start = 3;
            root = path[0..start];
        }
    } else if (path[0] == '/') {
        start = 1;
        root = path[0..start];
    }
    if (start == 0 and path.len >= 2 and path[0] == '.' and std.mem.indexOfScalar(u8, migration_separators, path[1]) != null) start = 2;
    const rest = path[start..];
    var parts = std.mem.splitAny(u8, rest, migration_separators);
    var count: usize = 0;
    var leaf: []const u8 = "";
    while (parts.next()) |part| {
        if (!migrationComponent(part) or count > max_migration_parents) return error.InvalidMigrationPath;
        count += 1;
        leaf = part;
    }
    if (!migrationLeaf(leaf, ".jsonl")) return error.InvalidMigrationPath;
    return .{ .root = root, .rest = rest, .leaf = leaf };
}

fn ordinaryMigrationDirectory(meta: Io.File.Stat) bool {
    // The pinned Windows backend classifies surrogate reparse points as
    // sym_link and any other reparse point as unknown, not directory.
    return meta.kind == .directory and meta.inode != 0;
}

fn sameMigrationDirectory(held: Io.File.Stat, named: Io.File.Stat) bool {
    return ordinaryMigrationDirectory(held) and ordinaryMigrationDirectory(named) and held.inode == named.inode;
}

const MigrationParents = struct {
    base: Io.Dir,
    root: []const u8,
    directories: [max_migration_parents + 1]Io.Dir = undefined,
    names: [max_migration_parents][]const u8 = undefined,
    count: usize = 0,

    fn open(io: Io, base: Io.Dir, path: MigrationPath) !MigrationParents {
        var result: MigrationParents = .{ .base = base, .root = path.root };
        errdefer result.close(io);
        const root_before = try base.statFile(io, path.root, .{ .follow_symlinks = false });
        if (!ordinaryMigrationDirectory(root_before)) return error.InvalidMigrationPath;
        result.directories[0] = try base.openDir(io, path.root, .{ .follow_symlinks = false });
        result.count = 1;
        if (!sameMigrationDirectory(root_before, try result.directory().stat(io))) return error.MigrationFileChanged;
        var rest = path.rest;
        while (std.mem.indexOfAny(u8, rest, migration_separators)) |cut| {
            const component = rest[0..cut];
            if (!migrationComponent(component) or result.count >= result.directories.len) return error.InvalidMigrationPath;
            const parent = result.directory();
            const before = try parent.statFile(io, component, .{ .follow_symlinks = false });
            if (!ordinaryMigrationDirectory(before)) return error.InvalidMigrationPath;
            result.names[result.count - 1] = component;
            result.directories[result.count] = try parent.openDir(io, component, .{ .follow_symlinks = false });
            result.count += 1;
            if (!sameMigrationDirectory(before, try result.directory().stat(io))) return error.MigrationFileChanged;
            rest = rest[cut + 1 ..];
        }
        if (!eq(rest, path.leaf)) return error.InvalidMigrationPath;
        try result.verify(io);
        return result;
    }

    fn directory(self: *const MigrationParents) Io.Dir {
        return self.directories[self.count - 1];
    }

    fn close(self: *MigrationParents, io: Io) void {
        while (self.count != 0) {
            self.count -= 1;
            self.directories[self.count].close(io);
        }
    }

    fn verify(self: *const MigrationParents, io: Io) !void {
        // Retain and revalidate every named ancestor through its held parent.
        // A whole-path no-follow stat would still traverse changed ancestors.
        const named_root = try self.base.statFile(io, self.root, .{ .follow_symlinks = false });
        if (!sameMigrationDirectory(try self.directories[0].stat(io), named_root)) return error.MigrationFileChanged;
        for (1..self.count) |i| {
            const named = self.directories[i - 1].statFile(io, self.names[i - 1], .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound, error.IsDir, error.SymLinkLoop => return error.MigrationFileChanged,
                else => return err,
            };
            if (!sameMigrationDirectory(try self.directories[i].stat(io), named)) return error.MigrationFileChanged;
        }
    }
};

fn migrationRegular(meta: Io.File.Stat) bool {
    return meta.kind == .file and meta.inode != 0 and meta.nlink == 1;
}

fn sameMigrationFile(before: Io.File.Stat, after: Io.File.Stat) bool {
    return migrationRegular(before) and migrationRegular(after) and before.inode == after.inode and
        before.size == after.size and before.permissions == after.permissions and
        before.mtime.nanoseconds == after.mtime.nanoseconds and before.ctime.nanoseconds == after.ctime.nanoseconds;
}

const MigrationFile = struct {
    file: Io.File,
    before: Io.File.Stat,

    fn open(io: Io, dir: Io.Dir, leaf: []const u8, source: bool) !MigrationFile {
        const before = try dir.statFile(io, leaf, .{ .follow_symlinks = false });
        if (!migrationRegular(before)) return error.ExpectedMigrationFile;
        if (before.size > session.Session.max_session_bytes) return error.SessionTooLarge;
        if (source) {
            if (comptime @hasDecl(Io.File.Permissions, "readOnly")) {
                if (if (comptime @import("builtin").os.tag == .windows) before.permissions.toAttributes().READONLY else before.permissions.readOnly()) return error.AccessDenied;
            }
        }
        var file = try dir.openFile(io, leaf, .{
            .mode = if (source) .read_write else .read_only,
            .allow_directory = false,
            .follow_symlinks = false,
            .resolve_beneath = true,
            .lock = if (source) .exclusive else .shared,
            .lock_nonblocking = true,
        });
        errdefer file.close(io);
        // The pinned Windows Threaded no-follow open is asynchronous, even
        // though 0.16.0 reports a synchronous file flag. Same-handle reads only.
        const target = @import("builtin");
        if (comptime target.os.tag == .windows and std.mem.eql(u8, target.zig_version_string, "0.16.0")) {
            const threaded = Io.Threaded.global_single_threaded.io().vtable;
            if (io.vtable.dirOpenFile == threaded.dirOpenFile and io.vtable.fileReadPositional == threaded.fileReadPositional)
                file.flags.nonblocking = true;
        }
        if (!sameMigrationFile(before, try file.stat(io))) return error.MigrationFileChanged;
        return .{ .file = file, .before = before };
    }

    fn named(self: MigrationFile, io: Io, dir: Io.Dir, leaf: []const u8) !void {
        const current = dir.statFile(io, leaf, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.IsDir, error.SymLinkLoop => return error.MigrationFileChanged,
            else => return err,
        };
        if (!sameMigrationFile(self.before, current) or !sameMigrationFile(self.before, try self.file.stat(io)))
            return error.MigrationFileChanged;
    }

    fn eof(self: MigrationFile, io: Io) !void {
        var extra: [1]u8 = undefined;
        if (try self.file.readPositionalAll(io, &extra, self.before.size) != 0) return error.MigrationFileChanged;
    }

    fn snapshot(self: MigrationFile, gpa: Allocator, io: Io, dir: Io.Dir, leaf: []const u8) ![]u8 {
        const bytes = try gpa.alloc(u8, @intCast(self.before.size));
        errdefer {
            std.crypto.secureZero(u8, bytes);
            gpa.free(bytes);
        }
        var offset: usize = 0;
        while (offset < bytes.len) {
            const part = bytes[offset..][0..@min(migration_chunk, bytes.len - offset)];
            if (try self.file.readPositionalAll(io, part, @intCast(offset)) != part.len or
                !sameMigrationFile(self.before, try self.file.stat(io))) return error.MigrationFileChanged;
            offset += part.len;
        }
        try self.eof(io);
        try self.named(io, dir, leaf);
        return bytes;
    }

    fn verify(self: MigrationFile, io: Io, dir: Io.Dir, leaf: []const u8, expected: []const u8) !void {
        if (self.before.size != expected.len) return error.MigrationFileChanged;
        try self.named(io, dir, leaf);
        var buffer: [migration_chunk]u8 = undefined;
        defer std.crypto.secureZero(u8, &buffer);
        var offset: usize = 0;
        while (offset < expected.len) {
            const part = buffer[0..@min(buffer.len, expected.len - offset)];
            if (try self.file.readPositionalAll(io, part, @intCast(offset)) != part.len or
                !eq(part, expected[offset..][0..part.len])) return error.MigrationFileChanged;
            if (!sameMigrationFile(self.before, try self.file.stat(io))) return error.MigrationFileChanged;
            offset += part.len;
        }
        try self.eof(io);
        try self.named(io, dir, leaf);
    }
};

fn migrationBackupIdentity(io: Io, file: Io.File) !Io.File.INode {
    const target = @import("builtin");
    // Pinned Windows Atomic creates a synchronous write-only file. Its
    // FileAllInformation stat requires broader access than the identity
    // query. Query the same held native handle; do not reopen it, grant
    // read access, or change its link/name or sharing mode.
    if (comptime target.os.tag == .windows and std.mem.eql(u8, target.zig_version_string, "0.16.0")) {
        const threaded = Io.Threaded.global_single_threaded.io().vtable;
        if (io.vtable.fileStat == threaded.fileStat and !file.flags.nonblocking) {
            const w = std.os.windows;
            var iosb: w.IO_STATUS_BLOCK = undefined;
            var info: w.FILE.INTERNAL_INFORMATION = undefined;
            // Native Atomic's dirCreateFileWindows uses SYNCHRONOUS_NONALERT.
            // The handle identity operation needs no FILE_READ_DATA.
            switch (w.ntdll.NtQueryInformationFile(file.handle, &iosb, &info, @sizeOf(w.FILE.INTERNAL_INFORMATION), .Internal)) {
                .SUCCESS => {
                    if (iosb.Information != @sizeOf(w.FILE.INTERNAL_INFORMATION)) return error.MigrationFileChanged;
                    return info.IndexNumber;
                },
                .ACCESS_DENIED => return error.AccessDenied,
                .CANCELLED => return error.Canceled,
                else => |err| return w.unexpectedStatus(err),
            }
        }
    }
    return (try file.stat(io)).inode;
}

fn migrationDigest(bytes: []const u8) [32]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return digest;
}

/// The sole in-place route: the caller names a local, quiescent legacy file,
/// a NEW .bak sibling and the exact SHA-256 reviewed by that caller. A verified
/// copy of every original byte survives an unsuccessful replacement attempt.
/// No implicit upgrade, directory search, following recorded paths, or model IO.
pub fn migrateInPlace(gpa: Allocator, io: Io, input: []const u8, backup: []const u8, expected: [32]u8) !MigrationInfo {
    if (!migrationLeaf(backup, ".bak")) return error.InvalidMigrationPath;
    const path = try localMigrationPath(input);
    var parents = try MigrationParents.open(io, .cwd(), path);
    defer parents.close(io);
    return migrateInPlaceAt(gpa, io, parents.directory(), &parents, path.leaf, backup, expected);
}

fn migrateInPlaceAt(gpa: Allocator, io: Io, dir: Io.Dir, parents: ?*const MigrationParents, leaf: []const u8, backup: []const u8, expected: [32]u8) !MigrationInfo {
    if (!migrationLeaf(leaf, ".jsonl") or !migrationLeaf(backup, ".bak")) return error.InvalidMigrationPath;
    if (parents) |held| try held.verify(io);
    const source = try MigrationFile.open(io, dir, leaf, true);
    defer source.file.close(io);
    const raw = try source.snapshot(gpa, io, dir, leaf);
    defer {
        std.crypto.secureZero(u8, raw);
        gpa.free(raw);
    }
    const reviewed = migrationDigest(raw);
    if (!eq(&reviewed, &expected)) return error.MigrationFileChanged;
    const migration = @import("../agent/session_migration.zig");
    var copy = try migration.migrate(gpa, raw);
    defer copy.deinit();
    const info: MigrationInfo = .{ .original_version = copy.original_version, .entries = copy.entries };
    if (info.original_version == 3) return info; // already current: no backup or source writes
    const verified = try migration.validate(gpa, copy.bytes);
    if (verified.original_version != 3 or verified.entries != info.entries or verified.output_bytes != copy.bytes.len)
        return error.InvalidSession;

    // Make the backup durable at the file level, with private mode where
    // supported. Publish without replacement, then reopen and verify bytes
    // and identity. Never remove a published backup on an error or retry.
    var original = try dir.createFileAtomic(io, backup, .{
        .replace = false,
        .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600),
    });
    defer original.deinit(io);
    try original.file.writePositionalAll(io, raw, 0);
    try original.file.sync(io);
    const backup_inode = try migrationBackupIdentity(io, original.file);
    try source.verify(io, dir, leaf, raw);
    if (parents) |held| try held.verify(io);
    try original.link(io);
    const saved = try MigrationFile.open(io, dir, backup, false);
    defer saved.file.close(io);
    if (saved.before.inode != backup_inode) return error.MigrationFileChanged;
    try saved.verify(io, dir, backup, raw);

    var replacement = try dir.createFileAtomic(io, leaf, .{ .replace = true, .permissions = source.before.permissions });
    defer replacement.deinit(io);
    try replacement.file.writePositionalAll(io, copy.bytes, 0);
    try replacement.file.sync(io);
    try saved.verify(io, dir, backup, raw);
    try source.verify(io, dir, leaf, raw);
    try saved.named(io, dir, backup);
    if (parents) |held| try held.verify(io);
    // The nonblocking exclusive source lock coordinates cooperating writers.
    // A portable rename has no conditional compare-and-swap against an
    // arbitrary noncooperating filesystem actor; do not use on a live file.
    // This single atomic replacement is the commit point; no fallible
    // transaction work follows. Recovery uses the verified, retained backup.
    try replacement.replace(io);
    return info;
}

fn publish(io: Io, path: []const u8, bytes: []const u8) !void {
    var file = try Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = false, .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600) });
    defer file.deinit(io);
    try file.file.writePositionalAll(io, bytes, 0);
    try file.file.sync(io);
    try file.link(io);
}

test "held backup identity matches its verified linked copy and Windows refuses an actual readonly source" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const fixture =
        \\{"type":"session","version":1,"id":"fictional-identity","cwd":"."}
        \\{"type":"message","message":{"role":"user","content":"fictional backup witness"}}
    ;
    var original = try tmp.dir.createFileAtomic(t.io, "identity.bak", .{
        .replace = false,
        .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600),
    });
    defer original.deinit(t.io);
    try original.file.writePositionalAll(t.io, fixture, 0);
    try original.file.sync(t.io);
    const inode = try migrationBackupIdentity(t.io, original.file);
    try original.link(t.io);
    const saved = try MigrationFile.open(t.io, tmp.dir, "identity.bak", false);
    defer saved.file.close(t.io);
    try t.expectEqual(inode, saved.before.inode);
    try t.expect(migrationRegular(saved.before));
    try saved.verify(t.io, tmp.dir, "identity.bak", fixture);

    if (comptime @import("builtin").os.tag == .windows) {
        // The pinned Windows stat reports default_file permissions. Force
        // a real readonly attribute on this throwaway file only, so the
        // actual read-write open refusal, rather than a mocked stat, proves
        // that no backup or migration can be created for it.
        const Native = struct {
            extern "kernel32" fn GetFileAttributesW(path: [*:0]const u16) callconv(.winapi) u32;
            extern "kernel32" fn SetFileAttributesW(path: [*:0]const u16, attributes: u32) callconv(.winapi) i32;
        };
        try tmp.dir.writeFile(t.io, .{ .sub_path = "readonly.jsonl", .data = fixture });
        const abs = try tmp.dir.realPathFileAlloc(t.io, "readonly.jsonl", t.allocator);
        defer t.allocator.free(abs);
        const wide = try std.unicode.utf8ToUtf16LeAllocZ(t.allocator, abs);
        defer t.allocator.free(wide);
        const readonly: u32 = @bitCast(std.os.windows.FILE.ATTRIBUTE{ .READONLY = true });
        const original_attributes = Native.GetFileAttributesW(wide.ptr);
        if (original_attributes == 0xffffffff) return error.TestUnexpectedResult;
        if (Native.SetFileAttributesW(wide.ptr, original_attributes | readonly) == 0) return error.TestUnexpectedResult;
        var restore_attributes = true;
        defer if (restore_attributes) {
            _ = Native.SetFileAttributesW(wide.ptr, original_attributes);
        };
        const observed_attributes = Native.GetFileAttributesW(wide.ptr);
        try t.expect(observed_attributes != 0xffffffff and observed_attributes & readonly != 0);
        try t.expectError(error.AccessDenied, migrateInPlaceAt(t.allocator, t.io, tmp.dir, null, "readonly.jsonl", "readonly.bak", migrationDigest(fixture)));
        const same = try tmp.dir.readFileAlloc(t.io, "readonly.jsonl", t.allocator, .limited(4096));
        defer t.allocator.free(same);
        try t.expectEqualStrings(fixture, same);
        try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "readonly.bak", .{ .follow_symlinks = false }));
        try t.expect(Native.SetFileAttributesW(wide.ptr, original_attributes) != 0);
        restore_attributes = false;
    }
}

test "explicit legacy migration preserves predecessor bytes across prepare and replace refusals" {
    const t = std.testing;
    const fixture =
        \\{"type":"session","version":1,"id":"private-fixture","cwd":"."}
        \\{"type":"message","message":{"role":"hookMessage","content":"private fictional message"}}
    ;
    const Probe = struct {
        const Stage = enum { linked_source, backup_denied, canceled, stale_source, stale_backup, replace_denied };
        threadlocal var stage: Stage = .backup_denied;
        threadlocal var directory: Io.Dir = undefined;
        threadlocal var staged: bool = false;
        threadlocal var denied_replace: bool = false;

        fn create(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.CreateFileAtomicOptions) Io.Dir.CreateFileAtomicError!Io.File.Atomic {
            if (dir.handle == directory.handle) {
                if (eq(path, "source.bak") and stage == .backup_denied) return error.AccessDenied;
                if (eq(path, "source.jsonl") and options.replace) {
                    if (stage == .canceled) return error.Canceled;
                    staged = true;
                }
            }
            return t.io.vtable.dirCreateFileAtomic(userdata, dir, path, options);
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            var meta = try t.io.vtable.dirStatFile(userdata, dir, path, options);
            if (dir.handle == directory.handle) {
                if (stage == .linked_source and eq(path, "source.jsonl")) meta.nlink = 2;
                if (staged and ((stage == .stale_backup and eq(path, "source.bak")) or
                    (stage == .stale_source and eq(path, "source.jsonl")))) meta.inode +%= 1;
            }
            return meta;
        }

        fn rename(userdata: ?*anyopaque, old_dir: Io.Dir, old: []const u8, new_dir: Io.Dir, new: []const u8) Io.Dir.RenameError!void {
            if (stage == .replace_denied and new_dir.handle == directory.handle and eq(new, "source.jsonl")) {
                denied_replace = true;
                return error.AccessDenied;
            }
            return t.io.vtable.dirRename(userdata, old_dir, old, new_dir, new);
        }
    };
    var vtable = t.io.vtable.*;
    vtable.dirCreateFileAtomic = Probe.create;
    vtable.dirStatFile = Probe.stat;
    vtable.dirRename = Probe.rename;
    const fault_io: Io = .{ .userdata = t.io.userdata, .vtable = &vtable };
    for ([_]Probe.Stage{ .linked_source, .backup_denied, .canceled, .stale_source, .stale_backup, .replace_denied }) |stage| {
        var tmp = t.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        Probe.stage = stage;
        Probe.directory = tmp.dir;
        Probe.staged = false;
        Probe.denied_replace = false;
        try tmp.dir.writeFile(t.io, .{ .sub_path = "source.jsonl", .data = fixture });
        const failure: anyerror = switch (stage) {
            .linked_source => error.ExpectedMigrationFile,
            .backup_denied, .replace_denied => error.AccessDenied,
            .canceled => error.Canceled,
            .stale_source, .stale_backup => error.MigrationFileChanged,
        };
        try t.expectError(failure, migrateInPlaceAt(t.allocator, fault_io, tmp.dir, null, "source.jsonl", "source.bak", migrationDigest(fixture)));
        const source = try tmp.dir.readFileAlloc(t.io, "source.jsonl", t.allocator, .limited(4096));
        defer t.allocator.free(source);
        try t.expectEqualStrings(fixture, source);
        const retained = stage != .linked_source and stage != .backup_denied;
        if (retained) {
            const backup = try tmp.dir.readFileAlloc(t.io, "source.bak", t.allocator, .limited(4096));
            defer t.allocator.free(backup);
            try t.expectEqualStrings(fixture, backup);
        } else try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "source.bak", .{ .follow_symlinks = false }));
        try t.expectEqual(stage == .replace_denied, Probe.denied_replace);
        // No uncommitted temporary file remains after these returned errors.
        var iter = tmp.dir.iterate();
        var count: usize = 0;
        while (try iter.next(t.io)) |entry| {
            try t.expect(eq(entry.name, "source.jsonl") or (retained and eq(entry.name, "source.bak")));
            count += 1;
        }
        try t.expectEqual(@as(usize, if (retained) 2 else 1), count);
    }
}

test "explicit in-place migration does not traverse a reparse component or lose backup on parent identity change" {
    const t = std.testing;
    const fixture =
        \\{"type":"session","version":2,"id":"fictional","cwd":"."}
        \\{"type":"message","id":"start","parentId":null,"message":{"role":"hookMessage","content":"fictional"}}
    ;
    const Probe = struct {
        threadlocal var reparse: bool = false;
        threadlocal var replaced_parent: bool = false;
        threadlocal var child_opens: usize = 0;

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (eq(path, "outer")) child_opens += 1;
            return t.io.vtable.dirOpenDir(userdata, dir, path, options);
        }

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            var meta = try t.io.vtable.dirStatFile(userdata, dir, path, options);
            if (eq(path, "outer")) {
                // A pinned Windows non-surrogate reparse point is .unknown.
                if (reparse) meta.kind = .unknown;
                if (replaced_parent) meta.inode +%= 1;
            }
            return meta;
        }

        fn create(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.CreateFileAtomicOptions) Io.Dir.CreateFileAtomicError!Io.File.Atomic {
            if (options.replace and eq(path, "source.jsonl")) replaced_parent = true;
            return t.io.vtable.dirCreateFileAtomic(userdata, dir, path, options);
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "outer/inner");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "outer/inner/source.jsonl", .data = fixture });
    var vtable = t.io.vtable.*;
    vtable.dirOpenDir = Probe.openDir;
    vtable.dirStatFile = Probe.stat;
    vtable.dirCreateFileAtomic = Probe.create;
    const fault_io: Io = .{ .userdata = t.io.userdata, .vtable = &vtable };
    const path = try localMigrationPath("outer/inner/source.jsonl");
    Probe.reparse = true;
    Probe.replaced_parent = false;
    Probe.child_opens = 0;
    try t.expectError(error.InvalidMigrationPath, MigrationParents.open(fault_io, tmp.dir, path));
    try t.expectEqual(@as(usize, 0), Probe.child_opens);
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "outer/inner/source.bak", .{ .follow_symlinks = false }));

    Probe.reparse = false;
    var parents = try MigrationParents.open(fault_io, tmp.dir, path);
    defer parents.close(fault_io);
    try t.expectEqual(@as(usize, 1), Probe.child_opens);
    try t.expectError(error.MigrationFileChanged, migrateInPlaceAt(t.allocator, fault_io, parents.directory(), &parents, path.leaf, "source.bak", migrationDigest(fixture)));
    try t.expect(Probe.replaced_parent);
    const source = try tmp.dir.readFileAlloc(t.io, "outer/inner/source.jsonl", t.allocator, .limited(4096));
    defer t.allocator.free(source);
    const backup = try tmp.dir.readFileAlloc(t.io, "outer/inner/source.bak", t.allocator, .limited(4096));
    defer t.allocator.free(backup);
    try t.expectEqualStrings(fixture, source);
    try t.expectEqualStrings(fixture, backup);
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
