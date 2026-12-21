//! Ephemeral, explicit fullscreen follow-up drafts. These are not saved,
//! advertised, or sent by this queue. A different active branch invalidates
//! them instead of silently moving draft text to another context.
const std = @import("std");
const Allocator = std.mem.Allocator;
const draft = @import("../tui/editor.zig");

const max_entries = 16;
const max_entry_bytes = 16 * 1024;
const max_bytes = 64 * 1024;

fn eql(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, left, right);
}

const Owner = struct {
    session: []u8,
    leaf: ?[]u8,

    fn init(a: Allocator, id: []const u8, leaf: ?[]const u8) !Owner {
        const session = try a.dupe(u8, id);
        errdefer a.free(session);
        return .{ .session = session, .leaf = if (leaf) |tip| try a.dupe(u8, tip) else null };
    }

    fn deinit(self: Owner, a: Allocator) void {
        a.free(self.session);
        if (self.leaf) |tip| a.free(tip);
    }

    fn matches(self: Owner, session: []const u8, leaf: ?[]const u8) bool {
        if (!eql(self.session, session)) return false;
        if (self.leaf) |tip| return eql(tip, leaf orelse return false);
        return leaf == null;
    }
};

pub const Queue = struct {
    items: std.ArrayList([]u8) = .empty,
    owner: ?Owner = null,
    bytes: usize = 0,

    pub fn deinit(self: *Queue, a: Allocator) void {
        self.clear(a);
        self.items.deinit(a);
        self.* = undefined;
    }

    fn clear(self: *Queue, a: Allocator) void {
        for (self.items.items) |item| a.free(item);
        self.items.clearRetainingCapacity();
        self.bytes = 0;
        if (self.owner) |bound| bound.deinit(a);
        self.owner = null;
    }

    pub fn len(self: *const Queue) usize {
        return self.items.items.len;
    }

    pub fn sync(self: *Queue, a: Allocator, session: []const u8, leaf: ?[]const u8) bool {
        const bound = self.owner orelse return false;
        if (bound.matches(session, leaf)) return false;
        self.clear(a);
        return true;
    }

    pub fn stage(self: *Queue, a: Allocator, text: []const u8, session: []const u8, leaf: ?[]const u8) !void {
        if (text.len > max_entry_bytes or std.mem.trim(u8, text, " \t\r\n").len == 0 or !draft.validDraft(text))
            return error.InvalidFollowUpDraft;
        if (self.len() >= max_entries or text.len > max_bytes - self.bytes) return error.FollowUpDraftQueueFull;
        if (self.owner) |owner| if (!owner.matches(session, leaf)) return error.FollowUpDraftContextChanged;
        const new_owner: ?Owner = if (self.owner == null) try Owner.init(a, session, leaf) else null;
        errdefer if (new_owner) |created| created.deinit(a);
        const message = try a.dupe(u8, text);
        errdefer a.free(message);
        try self.items.append(a, message);
        self.bytes += text.len;
        if (new_owner) |created| self.owner = created;
    }

    // Borrow only across the existing synchronous foreground editor read.
    pub fn latestForReview(self: *const Queue, session: []const u8, leaf: ?[]const u8) ?[]const u8 {
        const bound = self.owner orelse return null;
        if (!bound.matches(session, leaf) or self.len() == 0) return null;
        return self.items.items[self.len() - 1];
    }

    pub fn takeReviewedLatest(self: *Queue, a: Allocator, session: []const u8, leaf: ?[]const u8, reviewed: []const u8) ?[]u8 {
        const latest = self.latestForReview(session, leaf) orelse return null;
        if (latest.ptr != reviewed.ptr or latest.len != reviewed.len) return null;
        return self.take(a, true);
    }

    /// Transfer one allocation to the caller exactly once.
    pub fn take(self: *Queue, a: Allocator, recent: bool) ?[]u8 {
        if (self.len() == 0) return null;
        const text = if (recent) self.items.pop().? else self.items.orderedRemove(0);
        self.bytes -= text.len;
        if (self.len() == 0) self.clear(a);
        return text;
    }

    /// Only an explicitly dispatched item in this same session may advance
    /// the anchor for the other held drafts. An ordinary branch change
    /// goes through sync() instead and never rebinds them.
    pub fn afterDispatch(self: *Queue, a: Allocator, session: []const u8, leaf: ?[]const u8) !void {
        const old = self.owner orelse return;
        if (!eql(old.session, session)) {
            self.clear(a);
            return;
        }
        const advance = try Owner.init(a, session, leaf);
        self.owner = advance;
        old.deinit(a);
    }
};

test "follow-up drafts preserve exact FIFO and latest restore without following another branch" {
    const t = std.testing;
    const a = t.allocator;
    var q: Queue = .{};
    defer q.deinit(a);
    try q.stage(a, "one", "session", null);
    try q.stage(a, "/tree ", "session", null);
    try t.expectError(error.FollowUpDraftContextChanged, q.stage(a, "out of scope", "other", null));
    try t.expectError(error.InvalidFollowUpDraft, q.stage(a, "/login openai inert", "session", null));
    const first = q.take(a, false).?;
    defer a.free(first);
    try t.expectEqualStrings("one", first);
    try q.afterDispatch(a, "session", "tip-2");
    try t.expect(!q.sync(a, "session", "tip-2"));
    const restored = q.take(a, true).?;
    defer a.free(restored);
    try t.expectEqualStrings("/tree ", restored);
    try t.expectEqual(@as(usize, 0), q.len());
    try q.stage(a, "only original branch", "session", "tip-2");
    try t.expect(q.sync(a, "session", "other-tip"));
    try t.expect(q.take(a, false) == null);
}

test "held review only takes the same newest allocation under the same owner" {
    const t = std.testing;
    const a = t.allocator;
    var q: Queue = .{};
    defer q.deinit(a);
    try q.stage(a, "older", "owned", "tip");
    try q.stage(a, "newer", "owned", "tip");
    const older = q.items.items[0];
    const newest = q.latestForReview("owned", "tip").?;
    try t.expectEqualStrings("newer", newest);
    try t.expect(q.latestForReview("different", "tip") == null);
    try t.expect(q.takeReviewedLatest(a, "owned", "other-tip", newest) == null);
    try t.expect(q.takeReviewedLatest(a, "owned", "tip", older) == null);
    const equal_copy = try a.dupe(u8, newest);
    defer a.free(equal_copy);
    try t.expect(q.takeReviewedLatest(a, "owned", "tip", equal_copy) == null);
    try t.expectEqual(@as(usize, 2), q.len());
    try t.expectEqual(@as(usize, 10), q.bytes);
    try t.expect(q.latestForReview("owned", "tip").?.ptr == newest.ptr);

    const consumed = q.takeReviewedLatest(a, "owned", "tip", newest).?;
    defer a.free(consumed);
    try t.expectEqualStrings("newer", consumed);
    try t.expectEqual(@as(usize, 1), q.len());
    try t.expectEqual(@as(usize, 5), q.bytes);
    try t.expect(q.latestForReview("owned", "tip").?.ptr == older.ptr);
    try t.expectEqualStrings("older", older);
}

test "follow-up draft queue caps count and retained UTF-8 bytes" {
    const t = std.testing;
    const a = t.allocator;
    var q: Queue = .{};
    defer q.deinit(a);
    for (0..max_entries) |_| try q.stage(a, "text", "owned", null);
    try t.expectError(error.FollowUpDraftQueueFull, q.stage(a, "overflow", "owned", null));
    try t.expect(q.sync(a, "other", null));
    const text = try a.alloc(u8, max_entry_bytes);
    defer a.free(text);
    @memset(text, 'a');
    for (0..max_bytes / max_entry_bytes) |_| try q.stage(a, text, "owned", null);
    try t.expectError(error.FollowUpDraftQueueFull, q.stage(a, "another", "owned", null));
    try t.expectEqual(@as(usize, max_bytes), q.bytes);
}
