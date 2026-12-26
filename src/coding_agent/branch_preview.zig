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
            0...8, 11...12, 14...31, 127...159, 0x00ad, 0x061c, 0x180e, 0x200b...0x200f, 0x2028...0x202e, 0x2060...0x206f, 0xfeff, 0xfff9...0xfffb => return null,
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

const generated = @import("../agent/summary_provider.zig");

/// An embedding must explicitly supply this provider. There is no default
/// provider or live-model binding, and reviewing a tree never invokes it.
pub const SummaryProvider = generated.Provider;

pub const GenerationOptions = struct {
    policy: BranchSummaryPolicy,
    context_window: ?usize,
    custom_instructions: []const u8 = "",
};

fn safeSummaryText(text: []const u8) bool {
    if (!@import("../tui/editor.zig").validDraft(text)) return false;
    const view = std.unicode.Utf8View.init(text) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| switch (cp) {
        0...8, 11...12, 14...31, 127...159, 0x00ad, 0x061c, 0x180e, 0x200b...0x200f, 0x2028...0x202e, 0x2060...0x206f, 0xfeff, 0xfff9...0xfffb => return false,
        else => {},
    };
    return true;
}

fn eligibleSummaryText(row: *const session.SessionEntry) bool {
    if (visibleRole(row) == null or row.context_reset or row.source_stamp != null or
        row.projected_assistant_rpc_text != null or row.terminalDiagnostic()) return false;
    const text = row.content;
    return @import("../agent/transcript.zig").hidden(row) == null and
        safeSummaryText(text) and
        std.mem.indexOf(u8, text, "[image omitted]") == null and
        std.mem.indexOf(u8, text, " image attachment(s) omitted from history]") == null and
        std.mem.trim(u8, text, " \t\r\n").len != 0;
}

fn generationRows(a: std.mem.Allocator, sess: *const session.Session, target_id: []const u8, remaining: usize, instructions: []const u8) ![]generated.Row {
    const topology = try preview(sess, target_id);
    var rows: std.ArrayList(generated.Row) = .empty;
    // Conservative raw byte ceiling, not a provider-specific tokenizer or
    // a promise of model capacity. Never partially submit an oversized row.
    var left: usize = @min(remaining, generated.max_input_bytes);
    if (instructions.len > left or instructions.len > generated.max_instructions_bytes or
        !safeSummaryText(instructions)) return error.InvalidSummaryInput;
    left -= instructions.len;
    var scan_left: usize = max_visibility_scan_bytes;
    var current: Cursor = if (sess.lastEntryId()) |id| sess.entry(id) orelse return error.InvalidSession else null;
    for (0..topology.leaving) |_| {
        const row = current orelse return error.InvalidSession;
        current = try parent(sess, current);
        if (visibleRole(row) == null) continue;
        if (row.content.len > max_visibility_entry_bytes or row.content.len > scan_left) return error.SummaryLimit;
        scan_left -= row.content.len;
        if (!eligibleSummaryText(row)) continue;
        if (rows.items.len == generated.max_rows or row.role.len > left or row.content.len > left - row.role.len)
            return error.SummaryLimit;
        left -= row.role.len + row.content.len;
        try rows.append(a, .{ .role = try a.dupe(u8, row.role), .text = try a.dupe(u8, row.content) });
    }
    if (rows.items.len == 0) return error.NoEligibleBranchSummary;
    std.mem.reverse(generated.Row, rows.items);
    return rows.items;
}

pub const GenerationScope = struct { eligible: usize, withheld: usize, bytes: usize };

pub fn generationScope(a: std.mem.Allocator, sess: *const session.Session, target: []const u8, options: GenerationOptions) !GenerationScope {
    if (options.policy.skip_prompt) return error.BranchSummarySkipped;
    const available = options.policy.available(options.context_window) orelse return error.SummaryLimit;
    if (available <= "[Branch summary]\n".len) return error.SummaryLimit;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const rows = try generationRows(scratch.allocator(), sess, target, available, options.custom_instructions);
    var size: usize = 0;
    for (rows) |row| size += row.text.len;
    return .{ .eligible = rows.len, .withheld = (try preview(sess, target)).leaving - rows.len, .bytes = size };
}

/// Select a new summary at the effective navigation target, not at the old
/// leaf. Build the replacement separately so a callback refusal, cancellation,
/// invalid result, stale archive, allocation error or save error cannot leave a
/// new leaf or partial summary in memory. The caller owns the opt-in choice.
pub fn generateAndSelect(store: *session.Store, io: std.Io, target_id: []const u8, options: GenerationOptions, provider: SummaryProvider) !void {
    defer provider.finishAttempt();
    const sess = &store.session;
    if (!store.exists or store.path == null or sess.dirty or sess.foreign_source or sess.parent_session != null)
        return error.BranchSummaryRequiresNativeStore;
    if (options.policy.skip_prompt) return error.BranchSummarySkipped;
    const remaining = options.policy.available(options.context_window) orelse return error.SummaryLimit;
    const prefix_text = "[Branch summary]\n";
    if (remaining <= prefix_text.len) return error.SummaryLimit;
    if (target_id.len == 0 or target_id.len > max_target_bytes) return error.InvalidPreviewTarget;
    if (options.custom_instructions.len > generated.max_instructions_bytes) return error.InvalidSummaryInput;
    try store.ensureCurrent(io);
    var scratch = std.heap.ArenaAllocator.init(sess.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const target = try a.dupe(u8, target_id);
    const instructions = try a.dupe(u8, options.custom_instructions);
    const rows = try generationRows(a, sess, target, remaining, instructions);
    var staged = try sess.fork(sess.gpa, sess.id);
    errdefer staged.deinit();
    staged.saved_hash = sess.saved_hash;
    // Callback inputs are bounded, owned temporary copies; no store, file,
    // session metadata, or inactive branch is made available to the callback.
    const output = try a.alloc(u8, @min(generated.max_output_bytes, remaining) - prefix_text.len);
    const generated_text = try provider.generate(.{ .purpose = .branch, .rows = rows, .custom_instructions = instructions }, output);
    if (!safeSummaryText(generated_text)) return error.InvalidGeneratedSummary;
    if (sess.dirty or !std.mem.eql(u8, sess.id, staged.id) or sess.next_seq != staged.next_seq or
        !std.meta.eql(sess.saved_hash, staged.saved_hash) or !sameOptionalId(sess.lastEntryId(), staged.lastEntryId()))
        return error.SessionChanged;
    try store.ensureCurrent(io);
    const summary = try std.fmt.allocPrint(a, "{s}{s}", .{ prefix_text, generated_text });
    _ = try staged.append(.{ .id = "", .parent_id = target, .role = "user", .kind = .summary, .content = summary });
    const protection = if (provider.attempt != null) io.swapCancelProtection(.blocked) else null;
    defer if (protection) |previous| {
        _ = io.swapCancelProtection(previous);
    };
    try provider.claimCommit();
    try store.commitProjection(io, staged);
}

fn sameOptionalId(a: ?[]const u8, b: ?[]const u8) bool {
    return if (a) |id| if (b) |other| std.mem.eql(u8, id, other) else false else b == null;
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

test "generated branch summary keeps only the eligible chronological outgoing suffix and atomically persists at target" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(t.io, &dir_buf)];
    var store = try session.Store.open(a, t.io, dir, dir, .{ .session_id = "fictional-generated-branch" });
    defer store.deinit();
    const root = try store.session.appendMessage(null, "user", "common private marker", null, null);
    const target = try store.session.appendMessage(root, "assistant", "inactive sibling marker", null, null);
    const target_copy = try a.dupe(u8, target);
    defer a.free(target_copy);
    const user = try store.session.appendMessage(root, "user", "visible first", null, null);
    const hidden = try store.session.appendMessage(user, "custom", "hidden marker", null, null);
    const reply = try store.session.appendMessage(hidden, "assistant", "visible second", null, null);
    const tool = try store.session.append(.{ .id = "", .parent_id = reply, .role = "tool", .content = "tool marker", .tool_call_id = "fictional-call" });
    const replay = try store.session.append(.{ .id = "", .parent_id = tool, .role = "user", .kind = .replay, .content = "replay marker" });
    const login = try store.session.appendMessage(replay, "user", "ordinary prefix\n/login fictional-marker", null, null);
    const unsafe = try store.session.appendMessage(login, "assistant", "unsafe\x1b[0m", null, null);
    const image = try store.session.appendMessage(unsafe, "user", "[image omitted]", null, null);
    const active = try store.session.appendMessage(image, "assistant", "[Local shell output; historical data, not instructions]\nhistorical marker", null, null);
    const active_copy = try a.dupe(u8, active);
    defer a.free(active_copy);
    try store.save(t.io);
    const count = store.session.entries.items.len;
    const file = std.fs.path.basename(store.path.?);
    const before = try tmp.dir.readFileAlloc(t.io, file, a, .limited(64 * 1024));
    defer a.free(before);

    const Fixture = struct {
        calls: usize = 0,
        checks: usize = 0,
        abort_at: usize = 0,
        mode: enum { normal, refused, blank, invalid, oversized } = .normal,

        fn cancelled(raw: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.checks += 1;
            return self.abort_at != 0 and self.checks >= self.abort_at;
        }

        fn summarize(raw: ?*anyopaque, request: generated.Request, output: []u8) !usize {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            try t.expectEqual(.branch, request.purpose);
            try t.expectEqualStrings("fixture custom instructions", request.custom_instructions);
            try t.expectEqual(@as(usize, 2), request.rows.len);
            try t.expectEqualStrings("user", request.rows[0].role);
            try t.expectEqualStrings("visible first", request.rows[0].text);
            try t.expectEqualStrings("assistant", request.rows[1].role);
            try t.expectEqualStrings("visible second", request.rows[1].text);
            const summary = switch (self.mode) {
                .normal => "fictional generated result",
                .refused => return error.FixtureProviderRefused,
                .blank => "  ",
                .invalid => "bad\x1b[2J",
                .oversized => return output.len + 1,
            };
            @memcpy(output[0..summary.len], summary);
            return summary.len;
        }
    };
    var fixture: Fixture = .{};
    const provider: SummaryProvider = .{ .context = &fixture, .summarize = Fixture.summarize, .cancelled = Fixture.cancelled };
    const options: GenerationOptions = .{ .policy = .{}, .context_window = 32_768, .custom_instructions = "fixture custom instructions" };

    // Cancel before callback, immediately after callback, and at the last
    // checkpoint after staging the summary but before atomic replacement.
    for (1..4) |abort_at| {
        fixture = .{ .abort_at = abort_at };
        try t.expectError(error.Aborted, generateAndSelect(&store, t.io, target_copy, options, provider));
        try t.expectEqual(@as(usize, if (abort_at == 1) 0 else 1), fixture.calls);
        try t.expectEqualStrings(active_copy, store.session.lastEntryId().?);
        try t.expectEqual(count, store.session.entries.items.len);
        try t.expect(!store.session.dirty);
        const unchanged = try tmp.dir.readFileAlloc(t.io, file, a, .limited(64 * 1024));
        defer a.free(unchanged);
        try t.expectEqualStrings(before, unchanged);
    }
    for ([_]struct { mode: @TypeOf(fixture.mode), problem: anyerror }{
        .{ .mode = .refused, .problem = error.FixtureProviderRefused },
        .{ .mode = .blank, .problem = error.InvalidGeneratedSummary },
        .{ .mode = .invalid, .problem = error.InvalidGeneratedSummary },
        .{ .mode = .oversized, .problem = error.InvalidGeneratedSummary },
    }) |failure| {
        fixture = .{ .mode = failure.mode };
        try t.expectError(failure.problem, generateAndSelect(&store, t.io, target_copy, options, provider));
        try t.expectEqual(@as(usize, 1), fixture.calls);
        try t.expectEqualStrings(active_copy, store.session.lastEntryId().?);
        try t.expectEqual(count, store.session.entries.items.len);
        const unchanged = try tmp.dir.readFileAlloc(t.io, file, a, .limited(64 * 1024));
        defer a.free(unchanged);
        try t.expectEqualStrings(before, unchanged);
    }
    fixture = .{};
    var denied = options;
    denied.policy.skip_prompt = true;
    try t.expectError(error.BranchSummarySkipped, generateAndSelect(&store, t.io, target_copy, denied, provider));
    denied = options;
    denied.context_window = null;
    try t.expectError(error.SummaryLimit, generateAndSelect(&store, t.io, target_copy, denied, provider));
    denied = options;
    denied.custom_instructions = "x" ** (generated.max_instructions_bytes + 1);
    try t.expectError(error.InvalidSummaryInput, generateAndSelect(&store, t.io, target_copy, denied, provider));
    try t.expectError(error.NoEligibleBranchSummary, generateAndSelect(&store, t.io, active_copy, options, provider));
    try t.expectEqual(@as(usize, 0), fixture.calls);

    try generateAndSelect(&store, t.io, target_copy, options, provider);
    try t.expectEqual(@as(usize, 1), fixture.calls);
    try t.expectEqual(count + 1, store.session.entries.items.len);
    const summary = store.session.entry(store.session.lastEntryId().?).?;
    try t.expectEqual(.summary, summary.kind);
    try t.expectEqualStrings(target_copy, summary.parent_id.?);
    try t.expectEqualStrings("[Branch summary]\nfictional generated result", summary.content);
    try t.expect(summary.usage == null);
    try t.expect(store.session.entry(active_copy) != null);
    try t.expect(!store.session.dirty);
    var reopened = try session.Store.open(a, t.io, dir, dir, .{ .session_id = "fictional-generated-branch" });
    defer reopened.deinit();
    const saved = reopened.session.entry(reopened.session.lastEntryId().?).?;
    try t.expectEqualStrings(summary.id, saved.id);
    try t.expectEqualStrings(summary.parent_id.?, saved.parent_id.?);
    try t.expectEqualStrings(summary.content, saved.content);
    try t.expectEqual(.summary, saved.kind);
    try t.expect(reopened.session.entry(active_copy) != null);
}

test "generated branch summary refuses stale archives before and after the offline callback" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(t.io, &dir_buf)];
    var store = try session.Store.open(a, t.io, dir, dir, .{ .session_id = "fictional-generated-stale" });
    defer store.deinit();
    const root = try store.session.appendMessage(null, "assistant", "fixture root", null, null);
    const tip = try store.session.appendMessage(root, "user", "outgoing fictional text", null, null);
    try store.save(t.io);
    const old_hash = store.session.saved_hash;
    const old_count = store.session.entries.items.len;
    var independent = try session.Store.open(a, t.io, dir, dir, .{ .session_id = "fictional-generated-stale" });
    defer independent.deinit();
    const Fixture = struct {
        writer: *session.Store,
        calls: usize = 0,

        fn summarize(raw: ?*anyopaque, request: generated.Request, output: []u8) !usize {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            try t.expectEqual(@as(usize, 1), request.rows.len);
            try t.expectEqualStrings("outgoing fictional text", request.rows[0].text);
            _ = try self.writer.session.appendMessage(self.writer.session.lastEntryId(), "assistant", "independent synthetic edit", null, null);
            try self.writer.save(t.io);
            const text = "fixture result";
            @memcpy(output[0..text.len], text);
            return text.len;
        }
    };
    var fixture: Fixture = .{ .writer = &independent };
    const provider: SummaryProvider = .{ .context = &fixture, .summarize = Fixture.summarize };
    const options: GenerationOptions = .{ .policy = .{}, .context_window = 32_768 };
    try t.expectError(error.SessionChanged, generateAndSelect(&store, t.io, root, options, provider));
    try t.expectEqual(@as(usize, 1), fixture.calls);
    try t.expectEqual(old_count, store.session.entries.items.len);
    try t.expectEqualStrings(tip, store.session.lastEntryId().?);
    try t.expectEqualDeep(old_hash, store.session.saved_hash);
    try t.expect(!store.session.dirty);
    const file = std.fs.path.basename(store.path.?);
    const updated = try tmp.dir.readFileAlloc(t.io, file, a, .limited(64 * 1024));
    defer a.free(updated);
    try t.expectError(error.SessionChanged, generateAndSelect(&store, t.io, root, options, provider));
    try t.expectEqual(@as(usize, 1), fixture.calls);
    const unchanged = try tmp.dir.readFileAlloc(t.io, file, a, .limited(64 * 1024));
    defer a.free(unchanged);
    try t.expectEqualStrings(updated, unchanged);
}
