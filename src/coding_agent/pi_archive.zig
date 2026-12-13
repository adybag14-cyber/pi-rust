//! Active-branch Pi v3 exchange. This is a new archive, never an in-place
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
    api: ?[]const u8 = null,
    model: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    usage: ?ai.Usage,
    piZigUsageKnown: ?bool = null,
    piZigCostKnown: ?bool = null,
    piZigTimestampKnown: ?bool = null,
    stopReason: ?[]const u8 = null,
    toolCallId: ?[]const u8 = null,
    toolName: ?[]const u8 = null,
    isError: ?bool = null,

    pub fn from(arena: Allocator, e: *const session.SessionEntry) !Message {
        var blocks: std.ArrayList(Block) = .empty;
        if (e.content.len != 0 or e.tool_calls_json == null) {
            try blocks.append(arena, .{ .type = "text", .text = e.content });
        }
        if (e.tool_calls_json) |raw| {
            for (try ai.wire.uses(arena, raw)) |call| {
                try blocks.append(arena, .{ .type = "toolCall", .id = call.id, .name = call.function.name, .arguments = try ai.wire.arguments(arena, call.function.arguments) });
            }
        }
        const tool = eq(e.role, "tool");
        return .{
            .role = if (tool) "toolResult" else e.role,
            .content = blocks.items,
            .toolCallId = e.tool_call_id,
            .toolName = e.tool_name,
            .isError = if (tool) e.is_error else null,
            .timestamp = e.timestamp_ms,
            .api = e.api,
            .model = e.model,
            .provider = e.provider,
            .usage = e.usage,
            .stopReason = if (eq(e.role, "assistant")) if (e.tool_calls_json != null) "toolUse" else "stop" else null,
        };
    }
};

pub fn iso(a: Allocator, ms: i64) ![]const u8 {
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

fn line(out: *Io.Writer.Allocating, value: anytype) !void {
    try std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &out.writer);
    try out.writer.writeByte('\n');
    if (out.written().len > 32 * 1024 * 1024) return error.SessionTooLarge;
}

fn nullable(id: ?[]const u8) Value {
    return if (id) |v| .{ .string = v } else .null;
}

pub fn render(gpa: Allocator, sess: *const session.Session, now: i64) ![]u8 {
    const active = try sess.branchEntries(gpa);
    defer gpa.free(active);
    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const start = if (active.len == 0) now else active[0].timestamp_ms orelse now;
    const stamp = try iso(gpa, start);
    defer gpa.free(stamp);
    try line(&out, .{ .type = "session", .version = @as(usize, 3), .id = sess.id, .cwd = sess.cwd, .timestamp = stamp });
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    for (active) |entry| {
        defer _ = scratch.reset(.retain_capacity);
        var message = try Message.from(a, entry);
        if (message.timestamp == null) {
            message.timestamp = now;
            message.piZigTimestampKnown = false;
        }
        if (eq(message.role, "assistant")) {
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
        } else if (!eq(message.role, "user")) return error.UnsupportedMessageRole;
        try line(&out, .{
            .type = "message",
            .id = entry.id,
            .parentId = nullable(entry.parent_id),
            .timestamp = try iso(a, message.timestamp.?),
            .message = message,
        });
    }
    if (sess.name.len != 0) {
        var counter: usize = 0;
        var buf: [64]u8 = undefined;
        const id = while (true) : (counter += 1) {
            const candidate = try std.fmt.bufPrint(&buf, "pi-zig-info-{d}", .{counter});
            if (sess.entry(candidate) == null) break candidate;
        };
        try line(&out, .{ .type = "session_info", .id = id, .parentId = nullable(sess.lastEntryId()), .name = sess.name, .timestamp = try iso(a, now) });
    }
    return out.toOwnedSlice();
}

pub fn writeFile(gpa: Allocator, io: Io, sess: *const session.Session, path: []const u8) !void {
    if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".jsonl")) return error.ExpectedJsonlPath;
    const bytes = try render(gpa, sess, @intCast(Io.Timestamp.now(io, .real).toMilliseconds()));
    defer gpa.free(bytes);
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
