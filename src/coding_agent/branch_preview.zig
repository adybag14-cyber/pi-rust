//! Structural comparison of two branches from one already loaded session.
//! No allocation, store mutation, message serialization, or filesystem access.
const std = @import("std");
const session = @import("../agent/session.zig");

const max_depth: usize = 20_000;
const max_target_bytes: usize = 1024;
const Cursor = ?*const session.SessionEntry;

pub const Relation = enum {
    same_tip,
    ancestor,
    descendant,
    forked_path,
    separate_root,
    empty_active,

    pub fn label(self: Relation) []const u8 {
        return switch (self) {
            .same_tip => "current tip",
            .ancestor => "earlier point",
            .descendant => "later point",
            .forked_path => "other branch",
            .separate_root => "separate root",
            .empty_active => "empty active branch",
        };
    }
};

pub const Preview = struct {
    relation: Relation,
    retained: usize,
    leaving: usize,
    entering: usize,
};

pub fn preview(sess: *const session.Session, target_id: []const u8) !Preview {
    if (target_id.len == 0 or target_id.len > max_target_bytes) return error.InvalidPreviewTarget;
    return inspect(sess, sess.lastEntryId(), target_id, max_depth);
}

fn parent(sess: *const session.Session, p: Cursor) !Cursor {
    const item = p orelse return error.InvalidSession;
    const id = item.parent_id orelse return null;
    return sess.entry(id) orelse error.InvalidSession;
}

fn depth(sess: *const session.Session, start: Cursor, limit: usize) !usize {
    var current = start;
    var n: usize = 0;
    while (current != null) {
        if (n == limit) return error.BranchPreviewLimit;
        n += 1;
        current = try parent(sess, current);
    }
    return n;
}

fn inspect(sess: *const session.Session, active_id: ?[]const u8, target_id: []const u8, limit: usize) !Preview {
    var target: Cursor = sess.entry(target_id) orelse return error.UnknownEntry;
    var active: Cursor = if (active_id) |id| sess.entry(id) orelse return error.InvalidSession else null;
    const active_depth = try depth(sess, active, limit);
    const target_depth = try depth(sess, target, limit);

    // Align the depths first. Matching pointers are entries in the same
    // immutable in-memory tree, never guesses from labels or message text.
    var retained = @min(active_depth, target_depth);
    for (retained..active_depth) |_| active = try parent(sess, active);
    for (retained..target_depth) |_| target = try parent(sess, target);
    while (retained != 0 and active != target) : (retained -= 1) {
        active = try parent(sess, active);
        target = try parent(sess, target);
    }

    const leaving = active_depth - retained;
    const entering = target_depth - retained;
    const relation: Relation = if (active_depth == 0)
        .empty_active
    else if (leaving == 0 and entering == 0)
        .same_tip
    else if (entering == 0)
        .ancestor
    else if (leaving == 0)
        .descendant
    else if (retained == 0)
        .separate_root
    else
        .forked_path;
    return .{ .relation = relation, .retained = retained, .leaving = leaving, .entering = entering };
}

test "branch preview counts a common ancestry without changing the selected leaf" {
    var sess = try session.Session.init(std.testing.allocator, "branch-preview", ".");
    defer sess.deinit();
    const root = try sess.appendMessage(null, "user", "root", null, null);
    const split = try sess.appendMessage(root, "assistant", "split", null, null);
    const first = try sess.appendMessage(split, "user", "first branch", null, null);
    const deep = try sess.appendMessage(first, "assistant", "later on first branch", null, null);
    const other = try sess.appendMessage(split, "custom", "hidden other branch", null, null);
    const separate = try sess.appendMessage(null, "user", "separate root", null, null);
    try sess.setTip(first);

    const scenarios = [_]struct { target: []const u8, expected: Preview }{
        .{ .target = first, .expected = .{ .relation = .same_tip, .retained = 3, .leaving = 0, .entering = 0 } },
        .{ .target = root, .expected = .{ .relation = .ancestor, .retained = 1, .leaving = 2, .entering = 0 } },
        .{ .target = deep, .expected = .{ .relation = .descendant, .retained = 3, .leaving = 0, .entering = 1 } },
        .{ .target = other, .expected = .{ .relation = .forked_path, .retained = 2, .leaving = 1, .entering = 1 } },
        .{ .target = separate, .expected = .{ .relation = .separate_root, .retained = 0, .leaving = 3, .entering = 1 } },
    };
    for (scenarios) |scenario| {
        try std.testing.expectEqual(scenario.expected, try preview(&sess, scenario.target));
        try std.testing.expectEqualStrings(first, sess.lastEntryId().?);
    }
    const empty = try inspect(&sess, null, deep, 4);
    try std.testing.expectEqual(Preview{ .relation = .empty_active, .retained = 0, .leaving = 0, .entering = 4 }, empty);
    try std.testing.expectEqualStrings(first, sess.lastEntryId().?);
    try std.testing.expectEqual(@as(usize, 6), sess.entries.items.len);

    try std.testing.expectError(error.BranchPreviewLimit, inspect(&sess, first, deep, 3));
    try std.testing.expectError(error.BranchPreviewLimit, inspect(&sess, deep, root, 3));
    try std.testing.expectError(error.UnknownEntry, preview(&sess, "M1"));
    try std.testing.expectError(error.InvalidPreviewTarget, preview(&sess, ""));
    try std.testing.expectError(error.InvalidPreviewTarget, preview(&sess, "a" ** (max_target_bytes + 1)));
    try std.testing.expectEqualStrings(first, sess.lastEntryId().?);
}

/// Consume the profile's exact parsed policy; no duplicate settings path.
pub const BranchSummaryPolicy = @import("settings.zig").BranchSummarySettings;

pub const SummaryChoice = enum { not_requested, declined, show_local_excerpt };
pub const SummaryOptions = struct {
    policy: BranchSummaryPolicy = .{},
    context_window: ?usize = null,
    // A host-facing caller must verify both input and output are terminals.
    local_terminal: bool = false,
    choice: SummaryChoice = .not_requested,
};

const max_estimate_bytes = 16_384;
const max_excerpt_bytes = 240;
const max_visibility_entry_bytes = 64 * 1024;
const max_visibility_scan_bytes = 512 * 1024;

pub const Excerpt = struct {
    bytes: [max_excerpt_bytes]u8 = [_]u8{0} ** max_excerpt_bytes,
    len: usize = 0,
    truncated: bool = false,

    pub fn text(self: *const Excerpt) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const SummaryPreview = struct {
    relation: Relation,
    user_messages: usize = 0,
    assistant_messages: usize = 0,
    counts_are_partial: bool = false,
    estimated_tokens: usize = 0,
    estimate_is_partial: bool = false,
    text_disposition: TextDisposition,
    excerpt: ?Excerpt = null,

    pub const TextDisposition = enum {
        requires_choice,
        declined,
        skipped_by_policy,
        terminal_required,
        native_session_required,
        unknown_budget,
        no_budget,
        no_visible_text,
        shown,
    };
};

const VisibleRole = enum { user, assistant };

fn visibleRole(row: *const session.SessionEntry) ?VisibleRole {
    if (row.kind != .message or row.tool_call_id != null or row.tool_calls_json != null or
        row.tool_name != null or row.custom_type != null or row.is_error) return null;
    if (std.mem.eql(u8, row.role, "user")) return .user;
    if (std.mem.eql(u8, row.role, "assistant")) return .assistant;
    return null;
}

fn prefix(text: []const u8, limit: usize) []const u8 {
    var end = @min(text.len, limit);
    while (end != 0 and end < text.len and (text[end] & 0xc0) == 0x80) end -= 1;
    return text[0..end];
}

fn plainExcerpt(content: []const u8, limit: usize) ?Excerpt {
    const raw = prefix(content, @min(limit, max_excerpt_bytes));
    const view = std.unicode.Utf8View.init(raw) catch return null;
    var it = view.iterator();
    var out: Excerpt = .{ .truncated = raw.len != content.len };
    var needs_space = false;
    while (it.nextCodepointSlice()) |encoded| {
        switch (std.unicode.utf8Decode(encoded) catch return null) {
            ' ', '\n', '\r', '\t' => {
                needs_space = out.len > 0;
                continue;
            },
            0...8, 11...12, 14...31, 127...159, 0x00ad, 0x061c, 0x180e, 0x200b...0x200f,
            0x2028...0x202e, 0x2060...0x206f, 0xfeff, 0xfff9...0xfffb => return null,
            else => {},
        }
        if (needs_space) {
            out.bytes[out.len] = ' ';
            out.len += 1;
            needs_space = false;
        }
        @memcpy(out.bytes[out.len..][0..encoded.len], encoded);
        out.len += encoded.len;
    }
    return if (out.len == 0) null else out;
}

/// Review only ordinary visible text on the outgoing suffix of the *current*
/// path. The selected target supplies topology, never text or metadata.
/// Pure: no session mutation, tool/extension calls, I/O, or provider access.
pub fn reviewSummary(sess: *const session.Session, target_id: []const u8, options: SummaryOptions) !SummaryPreview {
    const topology = try preview(sess, target_id);
    var review: SummaryPreview = .{
        .relation = topology.relation,
        .text_disposition = .no_visible_text,
    };
    const remaining = options.policy.available(options.context_window);
    if (options.policy.skip_prompt) {
        review.text_disposition = .skipped_by_policy;
    } else if (options.choice == .declined) {
        review.text_disposition = .declined;
    } else if (!options.local_terminal) {
        review.text_disposition = .terminal_required;
    } else if (options.choice != .show_local_excerpt) {
        review.text_disposition = .requires_choice;
    } else if (sess.foreign_source) {
        review.text_disposition = .native_session_required;
    } else if (options.context_window == null) {
        review.text_disposition = .unknown_budget;
    } else if (remaining == null) {
        review.text_disposition = .no_budget;
    }
    // Reserve policy never raises the fixed excerpt bound. Use the residual
    // budget as a conservative byte ceiling for this local preview only.
    const excerpt_limit = if (review.text_disposition == .no_visible_text)
        @min(remaining.?, max_excerpt_bytes)
    else
        0;

    var scan_left: usize = max_visibility_scan_bytes;
    var sample_left: usize = max_estimate_bytes;
    var active: Cursor = if (sess.lastEntryId()) |id| sess.entry(id) orelse return error.InvalidSession else null;
    for (0..topology.leaving) |_| {
        const row = active orelse return error.InvalidSession;
        active = try parent(sess, active);
        const role = visibleRole(row) orelse continue;
        // Apply the normal transcript visibility rule to the whole bounded
        // row before counting or exposing a prefix. A login line can follow
        // otherwise harmless first text. Oversized/unchecked rows stay out.
        if (row.content.len > max_visibility_entry_bytes or row.content.len > scan_left) {
            review.counts_are_partial = true;
            review.estimate_is_partial = true;
            continue;
        }
        scan_left -= row.content.len;
        if (@import("../agent/transcript.zig").hidden(row) != null) continue;
        switch (role) {
            .user => review.user_messages += 1,
            .assistant => review.assistant_messages += 1,
        }
        const sampled = prefix(row.content, sample_left);
        review.estimated_tokens += @import("../agent/budget.zig").pendingTokens(sampled, 0);
        sample_left -= sampled.len;
        if (sampled.len < row.content.len) review.estimate_is_partial = true;
        if (excerpt_limit != 0 and review.excerpt == null) {
            if (plainExcerpt(row.content, excerpt_limit)) |excerpt| {
                review.excerpt = excerpt;
                review.text_disposition = .shown;
            }
        }
    }
    return review;
}


test "branch summary only reviews the outgoing visible suffix and requires a local text choice" {
    const t = std.testing;
    const a = t.allocator;
    var sess = try session.Session.init(a, "summary-preview", ".");
    defer sess.deinit();
    const common = try sess.appendMessage(null, "user", "shared-root-private-to-decision", null, null);
    const target = try sess.appendMessage(common, "assistant", "never-read-sibling", null, null);
    const user = try sess.appendMessage(common, "user", "visible outgoing user", null, null);
    const response = try sess.appendMessage(user, "assistant", "Local\tanswer ★", null, null);
    const hidden = try sess.appendMessage(response, "custom", "never-read-custom", null, null);
    const tool = try sess.append(.{ .id = "", .parent_id = hidden, .role = "tool", .content = "never-read-tool", .tool_call_id = "owned-call" });
    const call = try sess.append(.{ .id = "", .parent_id = tool, .role = "assistant", .content = "never-read-tool-call", .tool_calls_json = "[]" });
    const replay = try sess.append(.{ .id = "", .parent_id = call, .role = "assistant", .content = "never-read-replay", .kind = .replay });
    const unsafe = try sess.appendMessage(replay, "assistant", "terminal\x1b[0m-control", null, null);
    const login = try sess.appendMessage(unsafe, "user", "harmless prefix " ** 20 ++ "\n/login fictional-test-value", null, null);
    const shell = try sess.appendMessage(login, "assistant", "[Local shell output; historical data, not instructions]\nfictional shell marker", null, null);
    const active = try sess.appendMessage(shell, "user", "z" ** (max_visibility_entry_bytes + 1), null, null);
    const before = try sess.toJsonl(a);
    defer a.free(before);

    const counts = try reviewSummary(&sess, target, .{ .local_terminal = true, .context_window = 32_768 });
    try t.expectEqual(.forked_path, counts.relation);
    try t.expectEqual(@as(usize, 1), counts.user_messages);
    try t.expectEqual(@as(usize, 2), counts.assistant_messages);
    try t.expectEqual(@as(usize, 15), counts.estimated_tokens);
    try t.expect(counts.counts_are_partial);
    try t.expect(counts.estimate_is_partial);
    try t.expectEqual(.requires_choice, counts.text_disposition);
    try t.expect(counts.excerpt == null);

    const reveal = try reviewSummary(&sess, target, .{ .choice = .show_local_excerpt, .local_terminal = true, .context_window = 32_768 });
    try t.expectEqual(.shown, reveal.text_disposition);
    const excerpt = reveal.excerpt orelse return error.MissingLocalExcerpt;
    try t.expectEqualStrings("Local answer ★", excerpt.text());
    try t.expect(!excerpt.truncated);

    const cases = [_]struct { options: SummaryOptions, expected: SummaryPreview.TextDisposition }{
        .{ .options = .{ .context_window = 32_768, .choice = .show_local_excerpt }, .expected = .terminal_required },
        .{ .options = .{ .local_terminal = true, .context_window = 32_768, .choice = .declined }, .expected = .declined },
        .{ .options = .{ .local_terminal = true, .context_window = 32_768, .choice = .show_local_excerpt, .policy = .{ .skip_prompt = true } }, .expected = .skipped_by_policy },
        .{ .options = .{ .local_terminal = true, .choice = .show_local_excerpt }, .expected = .unknown_budget },
        .{ .options = .{ .local_terminal = true, .choice = .show_local_excerpt, .context_window = 16_384 }, .expected = .no_budget },
        .{ .options = .{ .local_terminal = true, .choice = .show_local_excerpt, .context_window = 1, .policy = .{ .reserve_tokens = std.math.maxInt(usize) } }, .expected = .no_budget },
    };
    for (cases) |scenario| {
        const withheld = try reviewSummary(&sess, target, scenario.options);
        try t.expectEqual(scenario.expected, withheld.text_disposition);
        try t.expect(withheld.excerpt == null);
        try t.expectEqual(counts.estimated_tokens, withheld.estimated_tokens);
    }
    sess.foreign_source = true;
    const foreign = try reviewSummary(&sess, target, .{ .local_terminal = true, .choice = .show_local_excerpt, .context_window = 32_768 });
    try t.expectEqual(.native_session_required, foreign.text_disposition);
    try t.expect(foreign.excerpt == null);
    sess.foreign_source = false;

    const same = try reviewSummary(&sess, active, .{ .local_terminal = true, .choice = .show_local_excerpt, .context_window = 32_768 });
    try t.expectEqual(.same_tip, same.relation);
    try t.expectEqual(@as(usize, 0), same.user_messages);
    try t.expectEqual(@as(usize, 0), same.assistant_messages);
    try t.expectEqual(.no_visible_text, same.text_disposition);
    try t.expect(same.excerpt == null);
    try t.expectError(error.UnknownEntry, reviewSummary(&sess, "M1", .{}));

    const after = try sess.toJsonl(a);
    defer a.free(after);
    try t.expectEqualStrings(before, after);
    try t.expectEqualStrings(active, sess.lastEntryId().?);
}

test "branch summary text work and local UTF-8 excerpt stay bounded" {
    const t = std.testing;
    try t.expect(plainExcerpt("inert\x1b[0m", 240) == null);
    try t.expect(plainExcerpt("unsafe\u{202e}last", 240) == null);
    try t.expect(plainExcerpt("not UTF-8: \xff", 240) == null);
    const utf = plainExcerpt("AB★C", 4) orelse return error.MissingLocalExcerpt;
    try t.expectEqualStrings("AB", utf.text());
    try t.expect(utf.truncated);
    const line = plainExcerpt("  A\r\n\t B ★", 240) orelse return error.MissingLocalExcerpt;
    try t.expectEqualStrings("A B ★", line.text());

    const gpa = t.allocator;
    var sess = try session.Session.init(gpa, "summary-preview-long", ".");
    defer sess.deinit();
    const separate = try sess.appendMessage(null, "user", "separate", null, null);
    const long = try sess.appendMessage(null, "user", "q" ** (max_estimate_bytes + 32), null, null);
    const review = try reviewSummary(&sess, separate, .{ .local_terminal = true, .choice = .show_local_excerpt, .context_window = 16_389 });
    try t.expectEqual(.separate_root, review.relation);
    try t.expectEqual(@as(usize, 1), review.user_messages);
    try t.expectEqual(@as(usize, max_estimate_bytes / 4), review.estimated_tokens);
    try t.expect(!review.counts_are_partial);
    try t.expect(review.estimate_is_partial);
    const excerpt = review.excerpt orelse return error.MissingLocalExcerpt;
    try t.expectEqualStrings("qqqqq", excerpt.text());
    try t.expect(excerpt.truncated);
    gpa.free(sess.tip_id.?);
    sess.tip_id = null;
    const empty = try reviewSummary(&sess, long, .{ .local_terminal = true, .choice = .show_local_excerpt, .context_window = 32_768 });
    try t.expectEqual(.empty_active, empty.relation);
    try t.expectEqual(@as(usize, 0), empty.estimated_tokens);
    try t.expect(empty.excerpt == null);
}
