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
        // Match Pi's blank-draft check without normalizing the held text.
        if (text.len > max_entry_bytes or @import("../agent/command_space.zig").trim(text).len == 0 or !draft.validDraft(text))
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

test "delayed idle follow-up refuses Unicode blank without disturbing queued drafts" {
    const t = std.testing;
    const a = t.allocator;
    const Io = std.Io;
    const Intent = @import("../tui/input.zig").Intent;
    const Delayed = struct {
        reader: Io.Reader,
        chunks: []const []const u8,
        part: usize = 0,
        offset: usize = 0,
        pause_next: bool = false,
        pauses: usize = 0,

        fn stream(r: *Io.Reader, out: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
            const self: *@This() = @fieldParentPtr("reader", r);
            if (self.part == self.chunks.len) return error.EndOfStream;
            if (self.pause_next) {
                self.pause_next = false;
                self.pauses += 1;
                return 0;
            }
            const chunk = self.chunks[self.part];
            const count = try out.write(limit.sliceConst(chunk[self.offset..]));
            self.offset += count;
            if (self.offset == chunk.len) {
                self.part += 1;
                self.offset = 0;
                self.pause_next = true;
            }
            return count;
        }
    };

    const blank = "\u{a0}\u{feff}\u{3000}";
    const older = "older held text";
    const newest = "\u{a0}newer held text\u{feff}";
    const session = "fictional-session";
    const leaf = "fictional-tip";
    var queue: Queue = .{};
    defer queue.deinit(a);
    try queue.stage(a, older, session, leaf);
    try queue.stage(a, newest, session, leaf);
    const original_latest = queue.latestForReview(session, leaf).?;

    var storage: [16]u8 = undefined;
    var delayed: Delayed = .{
        .reader = .{ .vtable = &.{ .stream = Delayed.stream }, .buffer = &storage, .seek = 0, .end = 0 },
        .chunks = &.{
            "\xc2",
            "\xa0\xef\xbb",
            "\xbf\xe3\x80",
            "\x80\x11\x03\x1b[1;",
            "3A\x1b[20",
            "0~discarded\r",
            "\nreview\x1b[2",
            "01~\x03after\x11",
        },
    };
    var bindings_arena = std.heap.ArenaAllocator.init(a);
    defer bindings_arena.deinit();
    const bindings = try @import("../tui/keys.zig").Bindings.parse(
        bindings_arena.allocator(),
        "{\"app.message.followUp\":\"ctrl+q\",\"app.message.dequeue\":\"alt+up\"}",
    );
    var intent: Intent = .submit;
    var opts: draft.Options = .{ .history = &.{}, .commands = &.{}, .bindings = bindings, .intent = &intent };

    const rejected = try draft.edit(&delayed.reader, a, null, opts, 256, false);
    defer a.free(rejected);
    try t.expectEqual(Intent.hold_follow_up, intent);
    try t.expectEqualStrings(blank, rejected);
    try t.expectError(error.InvalidFollowUpDraft, queue.stage(a, rejected, session, leaf));
    try t.expectEqual(@as(usize, 2), queue.len());
    try t.expectEqual(older.len + newest.len, queue.bytes);
    try t.expect(queue.latestForReview(session, leaf).?.ptr == original_latest.ptr);

    // The foreground caller may re-open the declined text exactly as typed.
    // Discard that review, then use the usual empty-editor recovery gesture.
    intent = .submit;
    opts.initial_literal = rejected;
    const discarded_blank = try draft.edit(&delayed.reader, a, null, opts, 256, false);
    defer a.free(discarded_blank);
    try t.expectEqual(Intent.submit, intent);
    try t.expectEqualStrings("", discarded_blank);
    opts.initial_literal = null;
    const recovery = try draft.edit(&delayed.reader, a, null, opts, 256, false);
    defer a.free(recovery);
    try t.expectEqual(Intent.restore_follow_up, intent);
    try t.expectEqualStrings("", recovery);

    intent = .submit;
    opts.initial_literal = queue.latestForReview(session, leaf).?;
    const canceled = try draft.edit(&delayed.reader, a, null, opts, 256, false);
    defer a.free(canceled);
    try t.expectEqual(Intent.submit, intent);
    try t.expectEqualStrings("", canceled);
    try t.expectEqual(@as(usize, 2), queue.len());
    try t.expect(queue.latestForReview(session, leaf).?.ptr == original_latest.ptr);
    try t.expectEqualStrings(newest, original_latest);

    opts.initial_literal = null;
    const next_draft = try draft.edit(&delayed.reader, a, null, opts, 256, false);
    defer a.free(next_draft);
    try t.expectEqual(Intent.hold_follow_up, intent);
    try t.expectEqualStrings("after", next_draft);
    try queue.stage(a, next_draft, session, leaf);
    for ([_][]const u8{ older, newest, "after" }) |expected| {
        const actual = queue.take(a, false).?;
        defer a.free(actual);
        try t.expectEqualStrings(expected, actual);
    }
    try t.expectEqual(@as(usize, 0), queue.len());
    try t.expectEqual(@as(usize, 7), delayed.pauses);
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
