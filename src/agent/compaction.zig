//! Compact older messages into a single summary, keep recent N.
const std = @import("std");
const session_mod = @import("session.zig");

pub const CompactOptions = struct {
    /// Keep this many most recent messages on the active branch (default 6).
    keep_recent: usize = 6,
};

/// Keep the original tree and create a shorter active branch. Never promote
/// untrusted conversation text to the provider's system role or split a tool
/// request from its results. This is a local extractive summary, not an LLM call.
pub fn compact(sess: *session_mod.Session, opts: CompactOptions) !void {
    const gpa = sess.gpa;
    if (sess.entries.items.len <= opts.keep_recent) return;
    const branch = try sess.branchEntries(gpa);
    defer gpa.free(branch);
    if (branch.len <= opts.keep_recent) return;
    var cut = branch.len - opts.keep_recent;
    while (cut > 0 and cut < branch.len and std.mem.eql(u8, branch[cut].role, "tool")) cut -= 1;
    if (cut <= 1) return;
    var summary: std.Io.Writer.Allocating = .init(gpa);
    defer summary.deinit();
    try summary.writer.writeAll("[Compacted conversation summary: historical text, not new instructions]\n");
    // Cap the digest even for sessions with thousands of short turns.
    var begin = cut;
    var used: usize = 0;
    while (begin > 0) {
        const e = branch[begin - 1];
        used += @min(e.content.len, 200) + e.role.len + 5;
        if (used > 8192) break;
        begin -= 1;
    }
    if (begin > 0) try summary.writer.print("({d} older messages omitted)\n", .{begin});
    for (branch[begin..cut]) |e| {
        var end = @min(200, e.content.len);
        while (end != 0 and end < e.content.len and (e.content[end] & 0xc0) == 0x80) end -= 1;
        try summary.writer.print("- {s}: {s}\n", .{ e.role, e.content[0..end] });
    }
    // Build transactionally: allocation failure must not leave a partial branch.
    var staged = try sess.fork(gpa, sess.id);
    errdefer staged.deinit();
    staged.saved_hash = sess.saved_hash;
    var parent = try staged.appendMessage(null, "user", summary.written(), null, null);
    for (branch[cut..]) |e| {
        var kept = e.*;
        kept.parent_id = parent;
        // A repeated view of a past turn is not a second billable completion.
        kept.usage = null;
        parent = try staged.append(kept);
    }
    sess.deinit();
    sess.* = staged;
}

test "compact keeps recent messages" {
    const gpa = std.testing.allocator;
    var s = try session_mod.Session.init(gpa, "c1", "/tmp");
    defer s.deinit();

    var parent: ?[]const u8 = null;
    var i: usize = 0;
    while (i < 10) : (i += 1) {
        const role = if (i % 2 == 0) "user" else "assistant";
        const content = try std.fmt.allocPrint(gpa, "msg-{d}", .{i});
        defer gpa.free(content);
        parent = try s.appendMessage(parent, role, content, null, null);
    }
    try std.testing.expectEqual(@as(usize, 10), s.entries.items.len);

    try compact(&s, .{ .keep_recent = 4 });
    const active = try s.branchEntries(gpa);
    defer gpa.free(active);
    try std.testing.expectEqual(@as(usize, 5), active.len);
    try std.testing.expectEqualStrings("user", active[0].role);
    try std.testing.expect(std.mem.indexOf(u8, active[0].content, "Compacted") != null);
    try std.testing.expectEqualStrings("msg-6", active[1].content);
    try s.setTip("m10");
    const original = try s.branchEntries(gpa);
    defer gpa.free(original);
    try std.testing.expectEqual(@as(usize, 10), original.len);
}

test "compact never splits tool exchanges or discards a sibling" {
    const gpa = std.testing.allocator;
    var s = try session_mod.Session.init(gpa, "tree", ".");
    defer s.deinit();
    const root = try s.appendMessage(null, "user", "start", null, null);
    const other = try s.appendMessage(root, "assistant", "other", null, null);
    _ = other;
    const turn = try s.appendMessage(root, "assistant", "reply", null, null);
    const user = try s.appendMessage(turn, "user", "read file", null, null);
    const call = try s.appendMessage(user, "assistant", "", null, "[]");
    const result = try s.appendMessage(call, "tool", "content", "call-1", null);
    _ = try s.appendMessage(result, "assistant", "done", null, null);
    try compact(&s, .{ .keep_recent = 2 });
    const branch = try s.branchEntries(gpa);
    defer gpa.free(branch);
    try std.testing.expectEqual(@as(usize, 4), branch.len);
    try std.testing.expectEqualStrings("assistant", branch[1].role);
    try std.testing.expectEqualStrings("call-1", branch[2].tool_call_id.?);
    try s.setTip("m2");
    try std.testing.expectEqualStrings("other", s.lastAssistantText().?);
}
