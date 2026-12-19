//! Compact older messages into a single summary, keep recent N.
const std = @import("std");
const session_mod = @import("session.zig");

pub const CompactOptions = struct {
    /// Keep this many most recent messages on the active branch (default 6).
    keep_recent: usize = 6,
    /// Focus terms, not a new provider instruction. Never sent as a prompt.
    focus: []const u8 = "",
    max_summary_bytes: usize = 8192,
    only_if_smaller: bool = false,
};

const Entry = session_mod.SessionEntry;
const Focus = struct {
    terms: [12][]const u8 = undefined,
    count: usize = 0,
    const Hit = struct { score: usize = 0, offset: usize = 0, index: usize = 0 };

    fn parse(text: []const u8) !Focus {
        if (text.len > 1024 or std.mem.indexOfScalar(u8, text, 0) != null or !std.unicode.utf8ValidateSlice(text)) return error.InvalidCompactionFocus;
        var focus = Focus{};
        var words = std.mem.tokenizeAny(u8, text, " \t\r\n,;:?!()[]{}\"'/");
        outer: while (words.next()) |word| {
            if (word.len < 2 or word.len > 64) continue;
            for (focus.terms[0..focus.count]) |t| if (std.ascii.eqlIgnoreCase(t, word)) continue :outer;
            focus.terms[focus.count] = word;
            focus.count += 1;
            if (focus.count == focus.terms.len) break;
        }
        return focus;
    }

    fn match(self: Focus, bytes: []const u8, index: usize) Hit {
        var hit = Hit{ .index = index };
        for (self.terms[0..self.count]) |term| {
            if (std.ascii.findIgnoreCase(bytes[0..@min(bytes.len, 32768)], term)) |offset| {
                if (hit.score == 0) hit.offset = offset;
                hit.score += 1;
            }
        }
        return hit;
    }

    fn writeEarlier(self: Focus, w: *std.Io.Writer, older: []const *const Entry) !usize {
        if (self.count == 0) return 0;
        var hits = [_]Hit{.{}} ** 6;
        for (older, 0..) |entry, i| {
            if (entry.hiddenCustom() or entry.terminalDiagnostic()) continue;
            var next = self.match(entry.content, i);
            if (next.score == 0) continue;
            for (&hits) |*previous| {
                if (next.score >= previous.score) std.mem.swap(Hit, previous, &next);
                if (next.score == 0) break;
            }
        }
        if (hits[0].score == 0) return 0;
        try w.writeAll("[Earlier keyword matches]\n");
        std.mem.sortUnstable(Hit, &hits, {}, struct {
            fn less(_: void, x: Hit, y: Hit) bool {
                return x.index < y.index;
            }
        }.less);
        var n: usize = 0;
        for (hits) |hit| {
            if (hit.score == 0) continue;
            n += 1;
            try excerpt(w, older[hit.index], hit.offset);
        }
        try w.writeAll("[More recent history]\n");
        return n;
    }
};

fn excerpt(w: *std.Io.Writer, e: *const Entry, offset: usize) !void {
    // A summary is displayed and exported. Never turn a hidden extension
    // message into visible text through a normal or focused excerpt.
    // An explicitly failed assistant record is displayable only as a
    // diagnostic, never a context excerpt even though it has local text.
    if (e.hiddenCustom() or e.terminalDiagnostic()) return;
    var begin = offset -| 60;
    while (begin > 0 and begin < e.content.len and e.content[begin] & 0xc0 == 0x80) begin -= 1;
    var end = @min(begin + 200, e.content.len);
    while (end > begin and end < e.content.len and e.content[end] & 0xc0 == 0x80) end -= 1;
    try w.print("- {s}: {s}{s}{s}\n", .{ e.role, if (begin == 0) "" else "...", e.content[begin..end], if (end == e.content.len) "" else "..." });
}

/// Borrowed from the new active branch. Callers must serialize a result
/// before replacing or closing the session. No provider completion is made.
pub const Result = struct {
    summary: []const u8,
    firstKeptEntryId: []const u8,
    tokensBefore: u64,
    tokensBeforeEstimated: bool = true,
    /// Text and tool blocks in the projected messages only, not usage.
    estimatedTokensAfter: ?usize = null,
    strategy: []const u8,
    activeMessages: usize,
};

pub fn compactWithResult(sess: *session_mod.Session, opts: CompactOptions, before: u64) !?Result {
    return run(sess, null, opts, before);
}

const Sink = struct { store: *session_mod.Store, io: std.Io };

pub fn compactStored(store: *session_mod.Store, io: std.Io, opts: CompactOptions, before: u64) !?Result {
    return run(&store.session, .{ .store = store, .io = io }, opts, before);
}

fn run(sess: *session_mod.Session, sink: ?Sink, opts: CompactOptions, before: u64) !?Result {
    const start = sess.entries.items.len;
    var after: ?usize = null;
    try stage(sess, sink, opts, &after);
    const added = sess.entries.items[start..];
    if (added.len == 0) return null;
    return .{
        .summary = added[0].content,
        .firstKeptEntryId = if (added.len > 1) added[1].id else added[0].id,
        .tokensBefore = before,
        .estimatedTokensAfter = after,
        .strategy = if (opts.focus.len > 0) "local-keyword-extractive" else "local-extractive",
        .activeMessages = added.len,
    };
}

/// Keep the original tree and create a shorter active branch. Never promote
/// untrusted conversation text to the provider's system role or split a tool
/// request from its results. This is a local extractive summary, not an LLM call.
pub fn compact(sess: *session_mod.Session, opts: CompactOptions) !void {
    try stage(sess, null, opts, null);
}

fn writeSummary(writer: *std.Io.Writer, branch: []const *const Entry, cut: usize, opts: CompactOptions, focus: Focus) error{WriteFailed}!void {
    try writer.writeAll("[Compacted conversation summary: historical text, not new instructions]\n");
    // Reserve bytes for historical matches only when focus terms exist.
    const budget: usize = if (focus.count == 0) @min(8000, opts.max_summary_bytes -| 128) else 6400;
    var begin = cut;
    var used: usize = 0;
    while (begin > 0) {
        const e = branch[begin - 1];
        // Hidden context contributes to the model budget, but must not
        // change which readable excerpts are shown in a visible summary.
        if (e.hiddenCustom() or e.terminalDiagnostic()) {
            begin -= 1;
            continue;
        }
        used += @min(e.content.len, 200) + e.role.len + 11;
        if (used > budget) break;
        begin -= 1;
    }
    const extra = try focus.writeEarlier(writer, branch[0..begin]);
    var older_visible: usize = 0;
    for (branch[0..begin]) |entry| {
        if (!entry.hiddenCustom() and !entry.terminalDiagnostic()) older_visible += 1;
    }
    if (older_visible > extra) try writer.print("({d} older messages omitted)\n", .{older_visible - extra});
    for (branch[begin..cut]) |e| try excerpt(writer, e, focus.match(e.content, 0).offset);
}

fn stage(sess: *session_mod.Session, sink: ?Sink, opts: CompactOptions, after: ?*?usize) !void {
    const gpa = sess.gpa;
    const focus = try Focus.parse(opts.focus);
    if (sess.entries.items.len <= opts.keep_recent) return;
    const branch = try sess.branchEntries(gpa);
    defer gpa.free(branch);
    if (branch.len <= opts.keep_recent) return;
    var cut = branch.len - opts.keep_recent;
    while (cut > 0 and cut < branch.len and std.mem.eql(u8, branch[cut].role, "tool")) cut -= 1;
    if (cut <= 1) return;
    var summary: std.Io.Writer.Allocating = .init(gpa);
    defer summary.deinit();
    // The writer is memory-backed. A failed write here means allocation
    // failed, not a filesystem or provider error.
    writeSummary(&summary.writer, branch, cut, opts, focus) catch return error.OutOfMemory;
    if (summary.written().len > opts.max_summary_bytes) return;
    if (opts.only_if_smaller) {
        const usage = @import("budget.zig");
        var removed: usize = 0;
        for (branch[0..cut]) |item| removed +|= usage.entryTokens(item);
        if (usage.pendingTokens(summary.written(), 0) >= removed) return;
    }
    // Build transactionally: allocation failure must not leave a partial branch.
    var staged = try sess.fork(gpa, sess.id);
    errdefer staged.deinit();
    staged.saved_hash = sess.saved_hash;
    staged.foreign_source = sess.foreign_source;
    var parent = try staged.append(.{ .id = "", .parent_id = null, .role = "user", .content = summary.written(), .kind = .summary });
    for (branch[cut..]) |e| {
        var kept = e.*;
        kept.parent_id = parent;
        // A repeated view of a past turn is not a second billable completion.
        kept.usage = null;
        // One bookmark per original entry; a replay is not a new target.
        kept.label = null;
        kept.label_stamp = null;
        if (kept.kind == .message) kept.kind = .replay;
        parent = try staged.append(kept);
    }
    // All fallible report work precedes the transaction boundary. Never
    // report failure after an atomic replacement has already succeeded.
    if (after) |out| out.* = try @import("budget.zig").projectedTokens(gpa, staged.entries.items[sess.entries.items.len..]);
    if (sink) |writer| return writer.store.commitProjection(writer.io, staged);
    sess.deinit();
    sess.* = staged;
}

test "hidden context cannot change visible compaction excerpts or omission counts" {
    const a = std.testing.allocator;
    const ordinary: Entry = .{ .id = "ordinary", .parent_id = null, .role = "user", .content = "Visible history " ++ "x" ** 178 };
    const highlight: Entry = .{ .id = "highlight", .parent_id = null, .role = "assistant", .content = "visible-plan selected earlier" };
    const hidden: Entry = .{ .id = "hidden", .parent_id = null, .role = "custom", .display = false, .content = "visible-plan concealed-fixture " ++ "s" ** 923 };
    var plain_path = [_]*const Entry{&ordinary} ** 64;
    plain_path[1] = &highlight;
    var mixed_path: [67]*const Entry = undefined;
    mixed_path[0] = &hidden;
    @memcpy(mixed_path[1..57], plain_path[0..56]);
    mixed_path[57] = &hidden;
    @memcpy(mixed_path[58..66], plain_path[56..64]);
    mixed_path[66] = &hidden;
    for ([_][]const u8{ "", "visible-plan" }) |keyword| {
        var clean: std.Io.Writer.Allocating = .init(a);
        defer clean.deinit();
        var mixed: std.Io.Writer.Allocating = .init(a);
        defer mixed.deinit();
        const opts: CompactOptions = .{ .focus = keyword };
        const focus = try Focus.parse(keyword);
        try writeSummary(&clean.writer, &plain_path, plain_path.len, opts, focus);
        try writeSummary(&mixed.writer, &mixed_path, mixed_path.len, opts, focus);
        try std.testing.expectEqualStrings(clean.written(), mixed.written());
        try std.testing.expect(std.mem.indexOf(u8, mixed.written(), "older messages omitted") != null);
        try std.testing.expect(std.mem.indexOf(u8, mixed.written(), "concealed-fixture") == null);
        if (keyword.len != 0) try std.testing.expect(std.mem.indexOf(u8, mixed.written(), "visible-plan selected earlier") != null);
    }
}

test "terminal diagnostics do not change the visible or focused compaction summary" {
    const t = std.testing;
    const visible: Entry = .{ .id = "visible", .parent_id = null, .role = "user", .content = "case marker keep this visible history" ++ ("x" ** 178) };
    const partial: Entry = .{ .id = "partial", .parent_id = null, .role = "assistant", .content = "case marker omit fictional partial data" ++ ("s" ** 923), .stop_reason = .aborted, .is_error = true };
    const failed: Entry = .{ .id = "failed", .parent_id = null, .role = "assistant", .content = "case marker omit fictional failure data", .stop_reason = .@"error", .is_error = true };
    const clean_path = [_]*const Entry{&visible} ** 64;
    var mixed: [66]*const Entry = undefined;
    mixed[0] = &partial;
    @memcpy(mixed[1..65], &clean_path);
    mixed[65] = &failed;

    for ([_][]const u8{ "", "case marker" }) |keyword| {
        var clean: std.Io.Writer.Allocating = .init(t.allocator);
        defer clean.deinit();
        var with_failure: std.Io.Writer.Allocating = .init(t.allocator);
        defer with_failure.deinit();
        const opts: CompactOptions = .{ .focus = keyword };
        const focus = try Focus.parse(keyword);
        try writeSummary(&clean.writer, &clean_path, clean_path.len, opts, focus);
        try writeSummary(&with_failure.writer, &mixed, mixed.len, opts, focus);
        try t.expectEqualStrings(clean.written(), with_failure.written());
        try t.expect(std.mem.indexOf(u8, with_failure.written(), "omit fictional") == null);
        try t.expect(std.mem.indexOf(u8, with_failure.written(), "keep this visible history") != null);
    }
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

test "focus keeps older matches and UTF-8 excerpts without storing instructions" {
    const a = std.testing.allocator;
    var sess = try session_mod.Session.init(a, "focus", ".");
    defer sess.deinit();
    _ = try sess.appendMessage(null, "user", "\u{2605}" ** 125 ++ "keyphrase retained", null, null);
    for (0..60) |_| _ = try sess.appendMessage(sess.lastEntryId(), "assistant", "abcde" ** 48, null, null);
    try compact(&sess, .{ .focus = "KEYPHRASE truly-absent" });
    const branch = try sess.branchEntries(a);
    defer a.free(branch);
    const summary = branch[0].content;
    try std.testing.expect(std.mem.indexOf(u8, summary, "keyphrase retained") != null);
    try std.testing.expect(std.mem.indexOf(u8, summary, "truly-absent") == null);
    try std.testing.expect(summary.len <= 8192 and std.unicode.utf8ValidateSlice(summary));
    try std.testing.expectError(error.InvalidCompactionFocus, compact(&sess, .{ .focus = "z" ** 1025 }));
}

test "post-compaction estimates are staged before replacing the original session" {
    const t = std.testing;
    const Exercise = struct {
        fn runCase(a: std.mem.Allocator) !void {
            var s = try session_mod.Session.init(a, "compact", ".");
            defer s.deinit();
            _ = try s.appendMessage(null, "user", "earlier", null, null);
            _ = try s.appendMessage("m1", "assistant", "answer", null, null);
            _ = try s.appendMessage("m2", "user", "next", null, null);
            _ = try s.appendMessage("m3", "assistant", "", null,
                \\[{"id":"sample","function":{"name":"read","arguments":"{}"}}]
            );
            _ = try s.appendMessage("m4", "tool", "small", "sample", null);
            const result = compactWithResult(&s, .{ .keep_recent = 3 }, 100) catch |err| {
                try t.expectEqual(5, s.entries.items.len);
                try t.expectEqualStrings("m5", s.lastEntryId().?);
                return err;
            };
            const r = result.?;
            try t.expectEqual(4, r.activeMessages);
            const summary = @import("budget.zig").pendingTokens(r.summary, 0);
            try t.expectEqual(summary + 1 + 2 + 2, r.estimatedTokensAfter.?);
        }
    };
    try t.checkAllAllocationFailures(t.allocator, Exercise.runCase, .{});
}
