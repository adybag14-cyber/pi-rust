//! Bounded per-session RPC input queues. Only the agent worker touches the
//! session; control requests exchange owned strings at safe turn boundaries.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const media = @import("../ai/images.zig");
const List = std.ArrayList(Pending);
const max_pending_items: usize = 64;
const max_pending_bytes: usize = 8 * 1024 * 1024;

pub const Pending = struct {
    text: []const u8,
    images: []const media.Image,
    // Only an explicit typed SDK queue admission may populate this field.
    custom_type: ?[]const u8 = null,
    display: bool = true,

    fn isDraft(self: Pending) bool {
        return self.custom_type == null;
    }
    fn isPlainDraft(self: Pending) bool {
        return self.isDraft() and self.images.len == 0;
    }

    fn size(self: Pending) usize {
        return self.text.len +| media.encodedSize(self.images) +| (if (self.custom_type) |kind| kind.len else 0);
    }
    fn deinit(self: Pending, a: Allocator) void {
        a.free(self.text);
        media.free(a, self.images);
        if (self.custom_type) |kind| a.free(kind);
    }
};

pub const Mode = enum { all, @"one-at-a-time" };
pub const Kind = enum { steer, followUp };

pub const Batch = struct {
    items: []const Pending,
    allocator: Allocator,

    pub fn deinit(self: Batch) void {
        for (self.items) |item| item.deinit(self.allocator);
        self.allocator.free(self.items);
    }
};

pub const Snapshot = struct {
    steering: []const []const u8,
    followUp: []const []const u8,
};

pub const VersionedSnapshot = struct {
    revision: u64,
    pending: Snapshot,
};

pub const LaneInventory = struct {
    text_only: usize,
    with_attachments: usize,
};

pub const Inventory = struct {
    revision: u64,
    steering: LaneInventory,
    follow_up: LaneInventory,
};

/// Classification only: no content, lengths, image identities or paths.
pub const PendingDraftKind = enum(u8) { text_only, attachment_only, text_with_attachments };

/// A value snapshot of one still-pending lane, never a claimed batch.
/// Only kinds[0..count] are populated. Revision is inbox-wide and saturates;
/// equal revisions do not guarantee equal previews.
pub const PendingLanePreview = struct {
    pub const maximum_items = 16;

    revision: u64,
    count: usize,
    kinds: [maximum_items]?PendingDraftKind,
    has_more: bool,
};

const Channel = struct {
    pending: List = .empty,
    mode: Mode = .@"one-at-a-time",

    fn discard(self: *Channel, a: Allocator) void {
        for (self.pending.items) |item| item.deinit(a);
        self.pending.clearRetainingCapacity();
    }
    fn copy(self: *Channel, arena: Allocator) ![]const []const u8 {
        const items = try arena.alloc([]const u8, self.draftCount());
        var i: usize = 0;
        for (self.pending.items) |item| {
            if (!item.isDraft()) continue;
            items[i] = try arena.dupe(u8, item.text);
            i += 1;
        }
        return items;
    }
    fn draftCount(self: *const Channel) usize {
        var drafts: usize = 0;
        for (self.pending.items) |item| {
            if (item.isDraft()) drafts += 1;
        }
        return drafts;
    }
    fn inventory(self: *const Channel) LaneInventory {
        var with_attachments: usize = 0;
        var text_only: usize = 0;
        for (self.pending.items) |item| {
            if (!item.isDraft()) continue;
            if (item.images.len != 0) with_attachments += 1 else text_only += 1;
        }
        return .{ .text_only = text_only, .with_attachments = with_attachments };
    }
};

// Internal bridge for the serialized SDK owner. The private SDK thunk runs
// after unlock and exposes only the text view, not this Inbox owner locator.
const PendingTextObserver = struct {
    receive: *const fn (*Inbox, Snapshot) void,
    storage: []u8,
    changed: bool = false,
    delivering: bool = false,
};

pub const Inbox = struct {
    io: Io,
    gpa: Allocator,
    mu: Io.Mutex = .init,
    steering: Channel = .{},
    follow: Channel = .{},
    bytes: usize = 0,
    typed_follow_up_enabled: bool = false,
    typed_steering_enabled: bool = false,
    // Cumulative over one explicit run, including claimed rows.
    typed_follow_up_count: usize = 0,
    typed_follow_up_content_bytes: usize = 0,
    // Read and changed only under mu, as part of the very same state
    // transition whose text may be copied for local RPC clients.
    revision: u64 = 0,
    active: std.atomic.Value(bool) = .init(false),
    canceled: std.atomic.Value(bool) = .init(false),
    retrying: std.atomic.Value(bool) = .init(false),
    request_wake: Io.Event = .unset,
    retry_cancel: Io.Event = .unset,
    compacting: std.atomic.Value(bool) = .init(false),
    message_count: std.atomic.Value(usize) = .init(0),
    pending_text_observer: ?PendingTextObserver = null,

    pub fn deinit(self: *Inbox) void {
        std.debug.assert(!self.busy());
        _ = self.dropPendingTextObserver();
        self.discard();
        self.steering.pending.deinit(self.gpa);
        self.follow.pending.deinit(self.gpa);
        self.* = undefined;
    }
    /// Internal SDK bridge. The owner serializes start, detach and all use of
    /// this Inbox. Reserve the existing byte bound before installing the hook.
    pub fn attachPendingTextObserver(self: *Inbox, receive: *const fn (*Inbox, Snapshot) void) !void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.busy() or self.deliveringPendingTextLocked()) return error.AgentBusy;
        if (self.pending_text_observer != null) return error.PendingQueueListenerAlreadyRegistered;
        const storage = try self.gpa.alloc(u8, max_pending_bytes);
        self.pending_text_observer = .{ .receive = receive, .storage = storage };
    }

    pub fn detachPendingTextObserver(self: *Inbox) !bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.busy() or self.deliveringPendingTextLocked()) return error.AgentBusy;
        return self.dropPendingTextObserver();
    }

    fn dropPendingTextObserver(self: *Inbox) bool {
        const prior = self.pending_text_observer orelse return false;
        self.pending_text_observer = null;
        self.gpa.free(prior.storage);
        return true;
    }

    fn deliveringPendingTextLocked(self: *const Inbox) bool {
        return if (self.pending_text_observer) |observer| observer.delivering else false;
    }

    fn markPendingTextChangedLocked(self: *Inbox) void {
        if (self.pending_text_observer) |*observer| observer.changed = true;
    }

    fn unlockAndDeliverPendingText(self: *Inbox) void {
        if (self.pending_text_observer) |*observer| {
            if (observer.changed and !observer.delivering) {
                observer.delivering = true;
                self.deliverPendingTextLocked(observer);
                // The borrowed frame has expired. At most one fresh repair if
                // trusted code reached a legacy mutator during that callback.
                if (observer.changed) self.deliverPendingTextLocked(observer);
                // Repeated mutation by the observer is outside its read-only
                // contract. Never loop or make a later failed operation emit.
                observer.changed = false;
                observer.delivering = false;
            }
        }
        self.mu.unlock(self.io);
    }

    fn deliverPendingTextLocked(self: *Inbox, observer: *PendingTextObserver) void {
        // Each owned pending text is already included in the original Inbox
        // count/byte bounds. Only populated views can escape to this callback.
        var text_rows: [max_pending_items][]const u8 = undefined;
        var used_rows: usize = 0;
        var used_bytes: usize = 0;
        const steering_count = self.steering.draftCount();
        for ([_][]const Pending{ self.steering.pending.items, self.follow.pending.items }) |lane| {
            for (lane) |draft| {
                if (!draft.isDraft()) continue;
                const owned_text = observer.storage[used_bytes..][0..draft.text.len];
                @memcpy(owned_text, draft.text);
                text_rows[used_rows] = owned_text;
                used_bytes += draft.text.len;
                used_rows += 1;
            }
        }
        observer.changed = false;
        self.mu.unlock(self.io);
        observer.receive(self, .{ .steering = text_rows[0..steering_count], .followUp = text_rows[steering_count..used_rows] });
        @memset(observer.storage[0..used_bytes], 0);
        self.mu.lockUncancelable(self.io);
    }

    fn discard(self: *Inbox) void {
        if (self.steering.draftCount() + self.follow.draftCount() != 0) self.revision +|= 1;
        self.steering.discard(self.gpa);
        self.follow.discard(self.gpa);
        self.bytes = 0;
    }
    pub fn begin(self: *Inbox, initial_count: usize) void {
        std.debug.assert(!self.busy());
        self.message_count.store(initial_count, .release);
        self.canceled.store(false, .release);
        self.active.store(true, .release);
    }
    /// Enabled only by the serialized, explicitly opted-in SDK prompt owner.
    pub fn beginTypedFollowUp(self: *Inbox) void {
        self.beginTypedRun(false);
    }

    /// The separate both-lane SDK prompt grants steering as well as follow-up.
    pub fn beginTypedQueuedCustomMessages(self: *Inbox) void {
        self.beginTypedRun(true);
    }

    fn beginTypedRun(self: *Inbox, allow_steering: bool) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        std.debug.assert(self.busy() and !self.typed_follow_up_enabled and !self.typed_steering_enabled);
        self.typed_follow_up_enabled = true;
        self.typed_steering_enabled = allow_steering;
        self.typed_follow_up_count = 0;
        self.typed_follow_up_content_bytes = 0;
    }

    /// Finish the opted-in admission without retaining unclaimed custom rows
    /// for an unrelated future run. Ordinary queued drafts stay pending.
    pub fn endTypedFollowUp(self: *Inbox) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        std.debug.assert(!self.busy());
        for ([_]*List{ &self.steering.pending, &self.follow.pending }) |lane| {
            var kept: usize = 0;
            for (lane.items) |item| {
                if (item.isDraft()) {
                    lane.items[kept] = item;
                    kept += 1;
                } else {
                    self.bytes -= item.size();
                    item.deinit(self.gpa);
                }
            }
            lane.shrinkRetainingCapacity(kept);
        }
        self.typed_follow_up_enabled = false;
        self.typed_steering_enabled = false;
        self.typed_follow_up_count = 0;
        self.typed_follow_up_content_bytes = 0;
    }

    pub fn busy(self: *Inbox) bool {
        return self.active.load(.acquire);
    }
    pub fn finish(self: *Inbox) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.active.store(false, .release);
    }
    pub fn aborted(self: *Inbox) bool {
        return self.canceled.load(.acquire);
    }
    pub fn abort(self: *Inbox) bool {
        self.mu.lockUncancelable(self.io);
        defer self.unlockAndDeliverPendingText();
        if (!self.busy()) return false;
        self.canceled.store(true, .release);
        self.request_wake.set(self.io);
        if (self.retrying.load(.acquire)) self.retry_cancel.set(self.io);
        const had_pending = self.steering.draftCount() + self.follow.draftCount() != 0;
        self.discard();
        if (had_pending) self.markPendingTextChangedLocked();
        return true;
    }
    // Reset under the same lock as abort, only after the preceding request
    // future has joined. The event belongs to the inbox, not a worker stack.
    pub fn requestEvent(self: *Inbox) !*Io.Event {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.aborted()) return error.Aborted;
        self.request_wake.reset();
        return &self.request_wake;
    }

    pub fn beginRetry(self: *Inbox) !void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.aborted()) return error.Aborted;
        self.retry_cancel.reset();
        self.retrying.store(true, .release);
    }
    pub fn abortRetry(self: *Inbox) bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (!self.retrying.load(.acquire)) return false;
        self.retry_cancel.set(self.io);
        return true;
    }
    pub fn waitRetry(self: *Inbox, delay_ms: usize) !void {
        const delay: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(@intCast(delay_ms)) } };
        const until = delay.toDeadline(self.io);
        defer self.retrying.store(false, .release);
        while (until.deadline.durationFromNow(self.io).raw.toNanoseconds() > 0) {
            self.retry_cancel.waitTimeout(self.io, until) catch |err| switch (err) {
                error.Timeout => continue, // permit spurious wakes, keep the original deadline
                else => return err,
            };
            break;
        }
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.retrying.store(false, .release);
        if (self.aborted()) return error.Aborted;
        if (self.retry_cancel.isSet()) return error.RetryCancelled;
    }
    pub fn count(self: *Inbox) usize {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.len();
    }

    pub fn draftCount(self: *Inbox) usize {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.steering.draftCount() + self.follow.draftCount();
    }

    pub fn inspect(self: *Inbox, after_revision: ?u64) ?Inventory {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (after_revision) |seen| {
            if (seen == self.revision and self.revision != std.math.maxInt(u64)) return null;
        }
        return .{
            .revision = self.revision,
            .steering = self.steering.inventory(),
            .follow_up = self.follow.inventory(),
        };
    }

    /// Inspect the oldest still-pending drafts in one lane. The bound is
    /// explicit, and this fresh observation neither reserves nor takes a draft.
    pub fn previewPendingLane(self: *Inbox, kind: Kind, limit: usize) error{InvalidQueuePreviewLimit}!PendingLanePreview {
        if (limit == 0 or limit > PendingLanePreview.maximum_items) return error.InvalidQueuePreviewLimit;
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        const lane = self.channel(kind);
        const pending = lane.pending.items;
        const draft_count = lane.draftCount();
        const prefix_len = @min(limit, draft_count);
        var result: PendingLanePreview = .{
            .revision = self.revision,
            .count = prefix_len,
            .kinds = [_]?PendingDraftKind{null} ** PendingLanePreview.maximum_items,
            .has_more = prefix_len < draft_count,
        };
        var slot: usize = 0;
        for (pending) |item| {
            if (!item.isDraft()) continue;
            if (slot == prefix_len) break;
            result.kinds[slot] = if (item.images.len == 0)
                .text_only
            else if (item.text.len == 0)
                .attachment_only
            else
                .text_with_attachments;
            slot += 1;
        }
        return result;
    }

    fn len(self: *Inbox) usize {
        return self.steering.pending.items.len + self.follow.pending.items.len;
    }
    pub fn setMode(self: *Inbox, kind: Kind, mode: Mode) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.channel(kind).mode = mode;
    }
    fn requireIdleModesLocked(self: *Inbox) !void {
        if (self.busy()) return error.AgentBusy;
        if (self.steering.pending.items.len != 0 or self.follow.pending.items.len != 0)
            return error.PendingMessages;
    }

    pub fn requireIdleModes(self: *Inbox) !void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        try self.requireIdleModesLocked();
    }

    /// The foreground dispatcher must own admission (no worker or other
    /// begin caller). Recheck under the lane lock before either setting.
    /// Omitted lanes, queue contents and revision remain unchanged.
    pub fn applyIdleModes(self: *Inbox, steering: ?Mode, follow_up: ?Mode) !void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        try self.requireIdleModesLocked();
        if (steering) |mode| self.steering.mode = mode;
        if (follow_up) |mode| self.follow.mode = mode;
    }

    pub fn modeFor(self: *Inbox, kind: Kind) Mode {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.channel(kind).mode;
    }
    fn channel(self: *Inbox, kind: Kind) *Channel {
        return if (kind == .steer) &self.steering else &self.follow;
    }
    pub fn push(self: *Inbox, kind: Kind, text: []const u8, require_busy: bool) !void {
        return self.pushInput(kind, text, &.{}, require_busy);
    }
    pub fn pushInput(self: *Inbox, kind: Kind, text: []const u8, images: []const media.Image, require_busy: bool) !void {
        self.mu.lockUncancelable(self.io);
        defer self.unlockAndDeliverPendingText();
        if (require_busy and !self.busy()) return error.TurnAlreadyFinished;
        if (self.busy() and self.aborted()) return error.Aborting;
        if (text.len == 0 and images.len == 0) return error.EmptyPrompt;
        const amount = text.len +| media.encodedSize(images);
        if (self.len() >= max_pending_items or amount > max_pending_bytes - self.bytes) return error.QueueFull;
        const owned = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(owned);
        const copy = try media.clone(self.gpa, images);
        errdefer media.free(self.gpa, copy);
        try self.channel(kind).pending.append(self.gpa, .{ .text = owned, .images = copy });
        self.bytes += amount;
        self.revision +|= 1;
        self.markPendingTextChangedLocked();
    }
    /// Private SDK admission after its typed message validation. Count and
    /// byte bounds include all queued items, plus cumulative opted-in limits.
    pub fn pushTypedFollowUp(self: *Inbox, custom_type: []const u8, content: []const u8, display: bool) !void {
        return self.pushTyped(.followUp, custom_type, content, display);
    }

    pub fn pushTypedSteering(self: *Inbox, custom_type: []const u8, content: []const u8, display: bool) !void {
        return self.pushTyped(.steer, custom_type, content, display);
    }

    fn pushTyped(self: *Inbox, kind: Kind, custom_type: []const u8, content: []const u8, display: bool) !void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (!self.busy() or !self.typed_follow_up_enabled) return error.TurnAlreadyFinished;
        if (kind == .steer and !self.typed_steering_enabled) return error.TypedSteeringNotEnabled;
        if (self.aborted()) return error.Aborting;
        if (self.typed_follow_up_count == 8) return error.TooManyTypedFollowUpMessages;
        if (content.len > 64 * 1024 - self.typed_follow_up_content_bytes) return error.TypedFollowUpBatchTooLarge;
        const amount = content.len +| custom_type.len;
        if (self.len() >= max_pending_items or amount > max_pending_bytes - self.bytes) return error.QueueFull;
        const owned_content = try self.gpa.dupe(u8, content);
        errdefer self.gpa.free(owned_content);
        const owned_type = try self.gpa.dupe(u8, custom_type);
        errdefer self.gpa.free(owned_type);
        try self.channel(kind).pending.append(self.gpa, .{ .text = owned_content, .images = &.{}, .custom_type = owned_type, .display = display });
        self.bytes += amount;
        self.typed_follow_up_count += 1;
        self.typed_follow_up_content_bytes += content.len;
    }

    fn discardDraftsLocked(self: *Inbox, lane: *Channel) usize {
        var kept: usize = 0;
        var discarded: usize = 0;
        for (lane.pending.items) |item| {
            if (item.isDraft()) {
                self.bytes -= item.size();
                item.deinit(self.gpa);
                discarded += 1;
            } else {
                lane.pending.items[kept] = item;
                kept += 1;
            }
        }
        lane.pending.shrinkRetainingCapacity(kept);
        return discarded;
    }

    pub fn clear(self: *Inbox) void {
        self.mu.lockUncancelable(self.io);
        defer self.unlockAndDeliverPendingText();
        const steering = self.discardDraftsLocked(&self.steering);
        const follow_up = self.discardDraftsLocked(&self.follow);
        if (steering + follow_up != 0) self.revision +|= 1;
        self.markPendingTextChangedLocked();
    }
    pub fn discardPendingLane(self: *Inbox, kind: Kind) usize {
        self.mu.lockUncancelable(self.io);
        defer self.unlockAndDeliverPendingText();
        const lane = self.channel(kind);
        const discarded = self.discardDraftsLocked(lane);
        if (discarded == 0) return 0;
        self.revision +|= 1;
        self.markPendingTextChangedLocked();
        return discarded;
    }

    /// Called by the idle session owner; neither lane's delivery mode changes.
    pub fn movePendingLane(self: *Inbox, from: Kind, to: Kind) !usize {
        self.mu.lockUncancelable(self.io);
        defer self.unlockAndDeliverPendingText();
        if (self.busy()) return error.AgentBusy;
        if (from == to) return error.SameQueueLane;

        const source = &self.channel(from).pending;
        const destination = &self.channel(to).pending;
        const moving = source.items.len;
        if (moving == 0) return 0;
        if (moving > max_pending_items or destination.items.len > max_pending_items - moving or
            self.bytes > max_pending_bytes) return error.QueueFull;

        try destination.ensureUnusedCapacity(self.gpa, moving);
        destination.appendSliceAssumeCapacity(source.items);
        source.clearRetainingCapacity();
        self.revision +|= 1;
        self.markPendingTextChangedLocked();
        return moving;
    }

    pub fn snapshot(self: *Inbox, arena: Allocator, discard_after_copy: bool) !Snapshot {
        self.mu.lockUncancelable(self.io);
        defer self.unlockAndDeliverPendingText();
        const result = Snapshot{ .steering = try self.steering.copy(arena), .followUp = try self.follow.copy(arena) };
        if (discard_after_copy) {
            const steering = self.discardDraftsLocked(&self.steering);
            const follow_up = self.discardDraftsLocked(&self.follow);
            if (steering + follow_up != 0) self.revision +|= 1;
            self.markPendingTextChangedLocked();
        }
        return result;
    }

    pub fn takeFrontTextDraft(self: *Inbox, allocator: Allocator, kind: Kind) !?[]u8 {
        self.mu.lockUncancelable(self.io);
        defer self.unlockAndDeliverPendingText();
        if (self.busy()) return error.AgentBusy;

        return self.takeFrontTextDraftLocked(allocator, kind);
    }

    /// Take only the reviewed lane's oldest pending plaintext. Use a preview
    /// of that lane from this same live Inbox. The owner still serializes begin.
    /// The revision covers both lanes' pending contents, not modes, activity,
    /// or ownership. On a fresh empty lane return null; free text with allocator.
    pub fn takeFrontTextDraftAtRevision(self: *Inbox, allocator: Allocator, kind: Kind, reviewed_revision: u64) !?[]u8 {
        self.mu.lockUncancelable(self.io);
        defer self.unlockAndDeliverPendingText();
        if (self.busy()) return error.AgentBusy;
        if (self.revision == std.math.maxInt(u64)) return error.QueueRevisionSaturated;
        if (self.revision != reviewed_revision) return error.StaleQueueRevision;

        return self.takeFrontTextDraftLocked(allocator, kind);
    }

    fn takeFrontTextDraftLocked(self: *Inbox, allocator: Allocator, kind: Kind) !?[]u8 {
        const pending = &self.channel(kind).pending;
        const slot = for (pending.items, 0..) |item, i| {
            if (item.isDraft()) break i;
        } else return null;
        const head = pending.items[slot];
        if (head.images.len != 0) return error.PendingDraftHasAttachments;

        const text = try allocator.dupe(u8, head.text);
        const removed = pending.orderedRemove(slot);
        self.bytes -= removed.text.len;
        removed.deinit(self.gpa);
        self.revision +|= 1;
        self.markPendingTextChangedLocked();
        return text;
    }

    pub fn takeTextDrafts(self: *Inbox, allocator: Allocator, kind: Kind) ![]const []const u8 {
        self.mu.lockUncancelable(self.io);
        defer self.unlockAndDeliverPendingText();
        const pending = &self.channel(kind).pending;
        var draft_count: usize = 0;
        for (pending.items) |item| {
            if (item.isPlainDraft()) draft_count += 1;
        }
        if (draft_count == 0) return &.{};
        const drafts = try allocator.alloc([]const u8, draft_count);
        errdefer allocator.free(drafts);
        var copied: usize = 0;
        errdefer {
            for (drafts[0..copied]) |text| allocator.free(text);
        }
        for (pending.items) |item| {
            if (!item.isPlainDraft()) continue;
            drafts[copied] = try allocator.dupe(u8, item.text);
            copied += 1;
        }
        var retained: usize = 0;
        for (pending.items) |item| {
            if (!item.isPlainDraft()) {
                pending.items[retained] = item;
                retained += 1;
            } else {
                self.bytes -= item.text.len;
                item.deinit(self.gpa);
            }
        }
        pending.shrinkRetainingCapacity(retained);
        self.revision +|= 1;
        self.markPendingTextChangedLocked();
        return drafts;
    }

    fn copyPlainDrafts(allocator: Allocator, pending: []const Pending) ![]const []const u8 {
        var plain_count: usize = 0;
        for (pending) |item| {
            if (item.isPlainDraft()) plain_count += 1;
        }
        if (plain_count == 0) return &.{};
        const result = try allocator.alloc([]const u8, plain_count);
        errdefer allocator.free(result);
        var copied: usize = 0;
        errdefer {
            for (result[0..copied]) |text| allocator.free(text);
        }
        for (pending) |item| {
            if (!item.isPlainDraft()) continue;
            result[copied] = try allocator.dupe(u8, item.text);
            copied += 1;
        }
        return result;
    }

    /// Copy both lanes before taking any pending plaintext draft. Claimed
    /// batches and drafts carrying attachments are not part of this take.
    pub fn takeAllPlainDrafts(self: *Inbox, allocator: Allocator) !Snapshot {
        self.mu.lockUncancelable(self.io);
        defer self.unlockAndDeliverPendingText();
        const steering = try copyPlainDrafts(allocator, self.steering.pending.items);
        errdefer {
            if (steering.len != 0) {
                for (steering) |text| allocator.free(text);
                allocator.free(steering);
            }
        }
        const follow_up = try copyPlainDrafts(allocator, self.follow.pending.items);
        const result: Snapshot = .{ .steering = steering, .followUp = follow_up };
        if (steering.len == 0 and follow_up.len == 0) return result;

        for ([_]*List{ &self.steering.pending, &self.follow.pending }, [_][]const []const u8{ steering, follow_up }) |lane, copied| {
            if (copied.len == 0) continue;
            var retained: usize = 0;
            for (lane.items) |item| {
                if (!item.isPlainDraft()) {
                    lane.items[retained] = item;
                    retained += 1;
                } else {
                    self.bytes -= item.text.len;
                    item.deinit(self.gpa);
                }
            }
            lane.shrinkRetainingCapacity(retained);
        }
        self.revision +|= 1;
        self.markPendingTextChangedLocked();
        return result;
    }

    /// Copy a coherent text-only view if the queue has changed. This never
    /// serializes images, and the caller does I/O after the queue lock is free.
    pub fn snapshotSince(self: *Inbox, arena: Allocator, revision: u64) !?VersionedSnapshot {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.revision == revision) return null;
        return .{
            .revision = self.revision,
            .pending = .{ .steering = try self.steering.copy(arena), .followUp = try self.follow.copy(arena) },
        };
    }

    /// Steering is delivered after a complete batch of tool results. Follow-up
    /// is delivered only when the model has stopped and no steering is pending.
    pub fn pop(self: *Inbox, final: bool) !?Batch {
        self.mu.lockUncancelable(self.io);
        defer self.unlockAndDeliverPendingText();
        if (self.aborted()) return error.Aborted;
        const selected = if (self.steering.pending.items.len != 0) &self.steering else if (final) &self.follow else return null;
        if (selected.pending.items.len == 0) {
            // Close admission under the same lock as the last queue check.
            if (final) self.active.store(false, .release);
            return null;
        }
        const n = if (selected.mode == .all) selected.pending.items.len else 1;
        const batch = try self.gpa.alloc(Pending, n);
        var took_draft = false;
        for (batch) |*item| {
            item.* = selected.pending.orderedRemove(0);
            self.bytes -= item.size();
            took_draft = took_draft or item.isDraft();
        }
        if (took_draft) {
            self.revision +|= 1;
            self.markPendingTextChangedLocked();
        }
        return .{ .allocator = self.gpa, .items = batch };
    }
};

test "typed both-lane admission shares capacity and keeps private rows out of ordinary takes" {
    const t = std.testing;
    const a = t.allocator;
    var queue: Inbox = .{ .gpa = a, .io = t.io };
    defer queue.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    defer {
        queue.finish();
        if (queue.typed_follow_up_enabled) queue.endTypedFollowUp();
    }

    queue.begin(0);
    queue.beginTypedFollowUp();
    try t.expectError(error.TypedSteeringNotEnabled, queue.pushTypedSteering("steer", "", false));
    try queue.pushTypedFollowUp("old", "", false);
    queue.finish();
    queue.endTypedFollowUp();
    try t.expectEqual(@as(usize, 0), queue.count());

    queue.begin(0);
    queue.beginTypedQueuedCustomMessages();
    const before = queue.inspect(null).?.revision;
    try queue.pushTypedFollowUp("follow", "late", false);
    try queue.pushTypedSteering("steer", "first", true);
    try t.expect(queue.inspect(before) == null);
    try t.expectEqual(@as(usize, 0), queue.draftCount());
    try t.expectEqual(@as(usize, 0), (try queue.previewPendingLane(.steer, 16)).count);
    try t.expectEqual(@as(usize, 0), (try queue.previewPendingLane(.followUp, 16)).count);
    try queue.push(.steer, "old steer", true);
    try queue.push(.followUp, "old follow", true);
    const text = try queue.snapshot(scratch, false);
    try t.expectEqual(@as(usize, 1), text.steering.len);
    try t.expectEqual(@as(usize, 1), text.followUp.len);
    try t.expectEqualStrings("old steer", text.steering[0]);
    try t.expectEqualStrings("old follow", text.followUp[0]);
    const inventory = queue.inspect(null).?;
    try t.expectEqual(@as(usize, 1), inventory.steering.text_only);
    try t.expectEqual(@as(usize, 1), inventory.follow_up.text_only);
    const both = try queue.takeAllPlainDrafts(scratch);
    try t.expectEqualStrings("old steer", both.steering[0]);
    try t.expectEqualStrings("old follow", both.followUp[0]);
    try t.expectEqual(@as(usize, 0), queue.discardPendingLane(.steer));
    try t.expectEqual(@as(usize, 0), queue.discardPendingLane(.followUp));
    try t.expectEqual(@as(usize, 0), (try queue.takeTextDrafts(scratch, .steer)).len);
    try t.expectEqual(@as(usize, 0), (try queue.takeTextDrafts(scratch, .followUp)).len);
    try t.expectError(error.AgentBusy, queue.movePendingLane(.steer, .followUp));
    try queue.push(.steer, "take steering", true);
    try queue.push(.followUp, "take follow", true);
    const recovered = try queue.snapshot(scratch, true);
    try t.expectEqualStrings("take steering", recovered.steering[0]);
    try t.expectEqualStrings("take follow", recovered.followUp[0]);
    try t.expectEqual(@as(usize, 2), queue.count());

    // Both typed lanes count toward the old aggregate even though the
    // ordinary draft views omit them.
    for (0..62) |_| try queue.push(.followUp, "capacity", true);
    try t.expectError(error.QueueFull, queue.pushTypedSteering("excess", "", false));
    try t.expectEqual(@as(usize, 62), queue.discardPendingLane(.followUp));
    const claimed = (try queue.pop(false)).?;
    defer claimed.deinit();
    try t.expectEqualStrings("steer", claimed.items[0].custom_type.?);
    try t.expectEqualStrings("first", claimed.items[0].text);
    try t.expect(try queue.pop(false) == null);
    const remaining = 64 * 1024 - "late".len - "first".len;
    try t.expectError(error.TypedFollowUpBatchTooLarge, queue.pushTypedSteering("too-large", "z" ** (remaining + 1), false));
    try queue.pushTypedSteering("large", "z" ** remaining, false);
    for (0..5) |slot| {
        if (slot % 2 == 0) try queue.pushTypedFollowUp("empty", "", false) else try queue.pushTypedSteering("empty", "", true);
    }
    try t.expectError(error.TooManyTypedFollowUpMessages, queue.pushTypedSteering("ninth", "", false));
    try t.expectError(error.TooManyTypedFollowUpMessages, queue.pushTypedFollowUp("ninth", "", false));
    try t.expectEqual(@as(usize, 8), queue.typed_follow_up_count);
    try t.expectEqual(@as(usize, 64 * 1024), queue.typed_follow_up_content_bytes);

    try queue.push(.steer, "retained steering draft", true);
    try queue.push(.followUp, "retained follow draft", true);
    queue.finish();
    queue.endTypedFollowUp();
    try t.expect(!queue.typed_follow_up_enabled and !queue.typed_steering_enabled);
    try t.expectEqual(@as(usize, 0), queue.typed_follow_up_count);
    try t.expectEqual(@as(usize, 2), queue.count());
    const left = try queue.snapshot(scratch, false);
    try t.expectEqualStrings("retained steering draft", left.steering[0]);
    try t.expectEqualStrings("retained follow draft", left.followUp[0]);
    try t.expectEqual(@as(usize, "retained steering draft".len + "retained follow draft".len), queue.bytes);
}

test "typed follow-up has bounded private ownership and preserves ordinary draft FIFO operations" {
    const t = std.testing;
    const a = t.allocator;
    var faults = t.FailingAllocator.init(a, .{});
    var queue: Inbox = .{ .gpa = faults.allocator(), .io = t.io };
    defer queue.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();

    try t.expectError(error.TurnAlreadyFinished, queue.pushTypedFollowUp("kind", "private fixture", false));
    queue.begin(0);
    queue.beginTypedFollowUp();
    defer {
        queue.finish();
        queue.endTypedFollowUp();
    }
    // The old aggregate byte and item limits also refuse typed admission
    // before allocating or consuming its per-run allowance.
    const full = try a.alloc(u8, max_pending_bytes);
    defer a.free(full);
    @memset(full, 'z');
    try queue.push(.followUp, full, true);
    try t.expectError(error.QueueFull, queue.pushTypedFollowUp("typed", "", false));
    try t.expectEqual(@as(usize, 1), queue.discardPendingLane(.followUp));
    for (0..64) |_| try queue.push(.followUp, "x", true);
    try t.expectError(error.QueueFull, queue.pushTypedFollowUp("typed", "", false));
    try t.expectEqual(@as(usize, 64), queue.discardPendingLane(.followUp));
    try t.expectEqual(@as(usize, 0), queue.typed_follow_up_count);
    const empty_revision = queue.inspect(null).?.revision;
    var kind = "typed".*;
    var content = "private fixture".*;
    try queue.pushTypedFollowUp(&kind, &content, false);
    @memset(&kind, 'x');
    @memset(&content, 'x');
    try t.expect(queue.inspect(empty_revision) == null);
    try t.expectEqual(@as(usize, 0), queue.draftCount());
    try t.expectEqual(@as(usize, 1), queue.count());
    try t.expectEqual(@as(usize, 0), (try queue.previewPendingLane(.followUp, 16)).count);
    try t.expectEqual(@as(usize, 0), (try queue.snapshot(scratch, false)).followUp.len);
    try t.expectEqual(@as(usize, 0), (try queue.takeTextDrafts(scratch, .followUp)).len);
    try t.expectEqual(@as(usize, 0), (try queue.takeAllPlainDrafts(scratch)).followUp.len);
    try t.expectEqual(@as(usize, 0), queue.discardPendingLane(.followUp));

    const saved_fail = faults.fail_index;
    faults.fail_index = faults.alloc_index;
    try t.expectError(error.OutOfMemory, queue.pushTypedFollowUp("other", "", true));
    faults.fail_index = saved_fail;
    try t.expectEqual(@as(usize, 1), queue.typed_follow_up_count);

    try queue.push(.followUp, "ordinary first", true);
    try queue.pushTypedFollowUp("empty", "", true);
    try queue.push(.followUp, "ordinary second", true);
    try queue.push(.steer, "priority", true);
    const old = try queue.snapshot(scratch, false);
    try t.expectEqual(@as(usize, 2), old.followUp.len);
    try t.expectEqualStrings("ordinary first", old.followUp[0]);
    try t.expectEqualStrings("ordinary second", old.followUp[1]);
    const preview = try queue.previewPendingLane(.followUp, 1);
    try t.expectEqual(@as(usize, 1), preview.count);
    try t.expect(preview.has_more);
    const steering = (try queue.pop(false)).?;
    defer steering.deinit();
    try t.expectEqualStrings("priority", steering.items[0].text);
    try t.expect(try queue.pop(false) == null);
    const taken = try queue.takeTextDrafts(scratch, .followUp);
    try t.expectEqualStrings("ordinary first", taken[0]);
    try t.expectEqualStrings("ordinary second", taken[1]);
    const first = (try queue.pop(true)).?;
    defer first.deinit();
    try t.expectEqualStrings("typed", first.items[0].custom_type.?);
    try t.expectEqualStrings("private fixture", first.items[0].text);
    try t.expect(!first.items[0].display);
    const remaining_bytes = 64 * 1024 - "private fixture".len;
    try t.expectError(error.TypedFollowUpBatchTooLarge, queue.pushTypedFollowUp("size", "z" ** (remaining_bytes + 1), false));
    try queue.pushTypedFollowUp("size", "z" ** remaining_bytes, false);
    for (0..5) |_| try queue.pushTypedFollowUp("literal", "", true);
    try t.expectError(error.TooManyTypedFollowUpMessages, queue.pushTypedFollowUp("ninth", "", false));
    try t.expectEqual(@as(usize, 8), queue.typed_follow_up_count);
    try t.expectEqual(@as(usize, 64 * 1024), queue.typed_follow_up_content_bytes);
    // The aggregate pending bound is shared with ordinary drafts.
    const pending_before = queue.count();
    for (0..64 - pending_before) |_| try queue.push(.followUp, "ordinary capacity", true);
    try t.expectError(error.QueueFull, queue.push(.followUp, "excess", true));
    const recovered = try queue.snapshot(scratch, true);
    try t.expectEqual(@as(usize, 64 - pending_before), recovered.followUp.len);
    try t.expectEqual(pending_before, queue.count());
    queue.setMode(.followUp, .all);
    const remaining = (try queue.pop(true)).?;
    defer remaining.deinit();
    try t.expectEqual(pending_before, remaining.items.len);
    try t.expectEqualStrings("empty", remaining.items[0].custom_type.?);
    try t.expectEqualStrings("size", remaining.items[1].custom_type.?);
    try t.expectEqual(@as(usize, 0), queue.draftCount());
    try t.expect(try queue.pop(true) == null);
}

test "pending lane preview is bounded and preserves claimed work at a saturated revision" {
    const t = std.testing;
    const a = t.allocator;
    var faults = t.FailingAllocator.init(a, .{});
    var queue: Inbox = .{ .gpa = faults.allocator(), .io = t.io };
    defer queue.deinit();
    const maximum = PendingLanePreview.maximum_items;
    const empty = try queue.previewPendingLane(.steer, 1);
    try t.expectEqual(@as(u64, 0), empty.revision);
    try t.expectEqual(@as(usize, 0), empty.count);
    try t.expect(!empty.has_more);
    for (empty.kinds) |entry| try t.expect(entry == null);
    try t.expectError(error.InvalidQueuePreviewLimit, queue.previewPendingLane(.steer, 0));
    try t.expectError(error.InvalidQueuePreviewLimit, queue.previewPendingLane(.followUp, maximum + 1));
    try t.expectError(error.InvalidQueuePreviewLimit, queue.previewPendingLane(.steer, std.math.maxInt(usize)));
    try t.expect(queue.inspect(empty.revision) == null);

    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    var picture: media.Builder = .{};
    try picture.add(scratch.allocator(), "GIF89a0000");
    const images = picture.items.items;

    queue.setMode(.steer, .@"one-at-a-time");
    queue.setMode(.followUp, .all);
    queue.begin(0);
    defer queue.finish();
    try queue.pushInput(.steer, "claimed fixture", images, true);
    const held = (try queue.pop(false)) orelse return error.MissingClaimedFixture;
    defer held.deinit();
    const held_image = held.items[0].images.ptr;
    try queue.push(.followUp, "other oldest", true);
    try queue.pushInput(.steer, "", images, true);
    try queue.push(.steer, "plain next", true);
    try queue.pushInput(.followUp, "other caption", images, true);
    try queue.pushInput(.steer, "captioned next", images, true);
    for (3..maximum + 1) |_| try queue.push(.steer, "more pending", true);
    const bytes_before = queue.bytes;
    const revision_before = queue.inspect(null).?.revision;

    const first = blk: {
        const fail_at = faults.fail_index;
        faults.fail_index = faults.alloc_index;
        defer faults.fail_index = fail_at;
        const single = try queue.previewPendingLane(.steer, 1);
        try t.expectEqual(@as(usize, 1), single.count);
        try t.expectEqual(@as(?PendingDraftKind, .attachment_only), single.kinds[0]);
        try t.expect(single.has_more);
        for (single.kinds[1..]) |entry| try t.expect(entry == null);

        const capped = try queue.previewPendingLane(.steer, maximum);
        try t.expectEqual(@as(usize, maximum), capped.count);
        try t.expectEqual(revision_before, capped.revision);
        try t.expect(capped.has_more);
        try t.expectEqual(@as(?PendingDraftKind, .text_only), capped.kinds[1]);
        try t.expectEqual(@as(?PendingDraftKind, .text_with_attachments), capped.kinds[2]);
        try t.expectEqual(@as(?PendingDraftKind, .text_only), capped.kinds[maximum - 1]);

        const other = try queue.previewPendingLane(.followUp, maximum);
        try t.expectEqual(@as(usize, 2), other.count);
        try t.expectEqual(revision_before, other.revision);
        try t.expect(!other.has_more);
        try t.expectEqual(@as(?PendingDraftKind, .text_only), other.kinds[0]);
        try t.expectEqual(@as(?PendingDraftKind, .text_with_attachments), other.kinds[1]);
        for (other.kinds[2..]) |entry| try t.expect(entry == null);
        break :blk capped;
    };
    try t.expect(!faults.has_induced_failure);
    try t.expectEqual(bytes_before, queue.bytes);
    try t.expect(queue.inspect(revision_before) == null);
    try t.expectEqual(@as(usize, maximum + 3), queue.count());
    try t.expectEqual(@as(usize, 1), held.items.len);
    try t.expect(held.items[0].images.ptr == held_image);
    try t.expectEqual(.@"one-at-a-time", queue.modeFor(.steer));
    try t.expectEqual(.all, queue.modeFor(.followUp));

    try queue.push(.followUp, "changed only other lane", true);
    const after_other = try queue.previewPendingLane(.steer, maximum);
    try t.expectEqual(first.revision + 1, after_other.revision);
    try t.expectEqual(first.count, after_other.count);
    try t.expectEqualDeep(first.kinds, after_other.kinds);
    try t.expectEqual(first.has_more, after_other.has_more);
    const other_before_claim = try queue.previewPendingLane(.followUp, maximum);

    const saturated = std.math.maxInt(u64);
    queue.mu.lockUncancelable(t.io);
    queue.revision = saturated;
    queue.mu.unlock(t.io);
    const old_at_cap = try queue.previewPendingLane(.steer, maximum);
    const next_claim = (try queue.pop(false)) orelse return error.MissingClaimedFixture;
    defer next_claim.deinit();
    const new_at_cap = try queue.previewPendingLane(.steer, maximum);
    try t.expectEqual(@as(u64, saturated), old_at_cap.revision);
    try t.expectEqual(old_at_cap.revision, new_at_cap.revision);
    try t.expectEqual(@as(?PendingDraftKind, .attachment_only), old_at_cap.kinds[0]);
    try t.expectEqual(@as(?PendingDraftKind, .text_only), new_at_cap.kinds[0]);
    try t.expectEqual(@as(usize, maximum), new_at_cap.count);
    try t.expect(old_at_cap.has_more and !new_at_cap.has_more);
    try t.expectEqual(@as(?PendingDraftKind, .attachment_only), first.kinds[0]);
    const other_after_claim = try queue.previewPendingLane(.followUp, maximum);
    try t.expectEqual(other_before_claim.count, other_after_claim.count);
    try t.expectEqual(other_before_claim.has_more, other_after_claim.has_more);
    try t.expectEqualDeep(other_before_claim.kinds, other_after_claim.kinds);
    try t.expect(held.items[0].images.ptr == held_image);
}

test "revision-checked idle text take preserves reviewed heads on refusal and copies before removal" {
    const t = std.testing;
    const a = t.allocator;
    const cap = std.math.maxInt(u64);
    var queue: Inbox = .{ .gpa = a, .io = t.io };
    defer queue.deinit();
    var forbid_copy = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    const no_copy = forbid_copy.allocator();

    const empty = try queue.previewPendingLane(.steer, 1);
    try t.expect(try queue.takeFrontTextDraftAtRevision(no_copy, .steer, empty.revision) == null);
    try t.expectEqual(@as(usize, 0), queue.bytes);
    try t.expect(queue.inspect(empty.revision) == null);

    try queue.push(.steer, "oldest plain", false);
    try queue.push(.steer, "second plain", false);
    try queue.push(.followUp, "other first", false);
    const before_other = try queue.previewPendingLane(.steer, 2);
    try queue.push(.followUp, "other second", false);
    const fresh = try queue.previewPendingLane(.steer, 2);
    try t.expectEqualDeep(before_other.kinds, fresh.kinds);
    try t.expectEqual(before_other.revision + 1, fresh.revision);
    try t.expectEqual(@as(usize, 2), fresh.count);
    const bytes_before = queue.bytes;
    const state_before = queue.inspect(null).?;
    const old_owned_address = @intFromPtr(queue.steering.pending.items[0].text.ptr);
    try t.expectError(error.StaleQueueRevision, queue.takeFrontTextDraftAtRevision(no_copy, .steer, before_other.revision));
    try t.expectError(error.StaleQueueRevision, queue.takeFrontTextDraftAtRevision(no_copy, .steer, cap));
    {
        queue.begin(0);
        defer queue.finish();
        try t.expectError(error.AgentBusy, queue.takeFrontTextDraftAtRevision(no_copy, .steer, before_other.revision));
        try t.expectError(error.AgentBusy, queue.takeFrontTextDraftAtRevision(no_copy, .steer, fresh.revision));
    }
    try t.expect(!forbid_copy.has_induced_failure);

    var rollback = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    try t.expectError(error.OutOfMemory, queue.takeFrontTextDraftAtRevision(rollback.allocator(), .steer, fresh.revision));
    try t.expect(rollback.has_induced_failure);
    try t.expectEqualDeep(state_before, queue.inspect(null).?);
    try t.expectEqual(bytes_before, queue.bytes);
    try t.expectEqual(old_owned_address, @intFromPtr(queue.steering.pending.items[0].text.ptr));
    try t.expectEqualStrings("oldest plain", queue.steering.pending.items[0].text);
    try t.expectEqualStrings("second plain", queue.steering.pending.items[1].text);

    const first = (try queue.takeFrontTextDraftAtRevision(a, .steer, fresh.revision)) orelse return error.MissingReviewedDraft;
    defer a.free(first);
    try t.expectEqualStrings("oldest plain", first);
    try t.expect(@intFromPtr(first.ptr) != old_owned_address);
    try t.expectEqual(bytes_before - first.len, queue.bytes);
    const remaining = try queue.previewPendingLane(.steer, 1);
    try t.expectEqual(fresh.revision + 1, remaining.revision);
    try t.expectEqual(@as(usize, 1), remaining.count);
    try t.expectEqualStrings("second plain", queue.steering.pending.items[0].text);
    try t.expectError(error.StaleQueueRevision, queue.takeFrontTextDraftAtRevision(no_copy, .steer, fresh.revision));

    // An identical-looking replacement is still a different pending head.
    try t.expectEqual(@as(usize, 1), queue.discardPendingLane(.steer));
    try queue.push(.steer, "second plain", false);
    const replacement = try queue.previewPendingLane(.steer, 1);
    try t.expectEqual(remaining.revision + 2, replacement.revision);
    try t.expectEqual(remaining.count, replacement.count);
    try t.expectEqualDeep(remaining.kinds, replacement.kinds);
    try t.expectError(error.StaleQueueRevision, queue.takeFrontTextDraftAtRevision(no_copy, .steer, remaining.revision));

    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    var picture: media.Builder = .{};
    try picture.add(scratch.allocator(), "GIF89a0000");
    try t.expectEqual(@as(usize, 1), queue.discardPendingLane(.steer));
    try queue.pushInput(.steer, "", picture.items.items, false);
    try queue.pushInput(.steer, "mixed", picture.items.items, false);
    try queue.push(.steer, "last comparable", false);
    try queue.push(.steer, "only legacy at cap", false);
    const pictured = try queue.previewPendingLane(.steer, 3);
    try t.expectEqual(@as(?PendingDraftKind, .attachment_only), pictured.kinds[0]);
    try t.expectEqual(@as(?PendingDraftKind, .text_with_attachments), pictured.kinds[1]);
    try t.expectEqual(@as(?PendingDraftKind, .text_only), pictured.kinds[2]);
    const pictured_bytes = queue.bytes;
    try t.expectError(error.StaleQueueRevision, queue.takeFrontTextDraftAtRevision(no_copy, .steer, replacement.revision));
    try t.expectError(error.PendingDraftHasAttachments, queue.takeFrontTextDraftAtRevision(no_copy, .steer, pictured.revision));
    try t.expectEqualDeep(pictured, try queue.previewPendingLane(.steer, 3));
    try t.expectEqual(pictured_bytes, queue.bytes);
    const held = blk: {
        queue.begin(0);
        defer queue.finish();
        break :blk (try queue.pop(false)) orelse return error.MissingClaimedFixture;
    };
    defer held.deinit();
    const held_images = held.items[0].images.ptr;
    const mixed = try queue.previewPendingLane(.steer, 3);
    const mixed_bytes = queue.bytes;
    try t.expectEqual(@as(?PendingDraftKind, .text_with_attachments), mixed.kinds[0]);
    try t.expectError(error.PendingDraftHasAttachments, queue.takeFrontTextDraftAtRevision(no_copy, .steer, mixed.revision));
    try t.expectEqualDeep(mixed, try queue.previewPendingLane(.steer, 3));
    try t.expectEqual(mixed_bytes, queue.bytes);
    {
        queue.begin(0);
        defer queue.finish();
        const claimed_mixed = (try queue.pop(false)) orelse return error.MissingClaimedFixture;
        defer claimed_mixed.deinit();
        try t.expectEqualStrings("mixed", claimed_mixed.items[0].text);
    }

    // A successful take can reach saturation; subsequent checked takes fail.
    queue.mu.lockUncancelable(t.io);
    queue.revision = cap - 1;
    queue.mu.unlock(t.io);
    const last = try queue.previewPendingLane(.steer, 1);
    const final_comparable = (try queue.takeFrontTextDraftAtRevision(a, .steer, last.revision)) orelse return error.MissingReviewedDraft;
    defer a.free(final_comparable);
    try t.expectEqualStrings("last comparable", final_comparable);
    const saturated = try queue.previewPendingLane(.steer, 1);
    try t.expectEqual(@as(u64, cap), saturated.revision);
    const saturated_bytes = queue.bytes;
    {
        queue.begin(0);
        defer queue.finish();
        try t.expectError(error.AgentBusy, queue.takeFrontTextDraftAtRevision(no_copy, .steer, saturated.revision));
    }
    try t.expectError(error.QueueRevisionSaturated, queue.takeFrontTextDraftAtRevision(no_copy, .steer, saturated.revision));
    try t.expectError(error.QueueRevisionSaturated, queue.takeFrontTextDraftAtRevision(no_copy, .steer, last.revision));
    try t.expectEqualDeep(saturated, try queue.previewPendingLane(.steer, 1));
    try t.expectEqual(saturated_bytes, queue.bytes);
    const legacy = (try queue.takeFrontTextDraft(a, .steer)) orelse return error.MissingLegacyDraft;
    defer a.free(legacy);
    try t.expectEqualStrings("only legacy at cap", legacy);
    try t.expect(try queue.takeFrontTextDraft(no_copy, .steer) == null);
    try t.expectError(error.QueueRevisionSaturated, queue.takeFrontTextDraftAtRevision(no_copy, .steer, saturated.revision));
    try t.expect(!forbid_copy.has_induced_failure);
    try t.expectEqualStrings("oldest plain", first);
    try t.expectEqual(@as(usize, 1), held.items.len);
    try t.expect(held.items[0].images.ptr == held_images);
    try t.expectEqual(@as(usize, 2), queue.count());
    try t.expectEqual(@as(usize, "other first".len + "other second".len), queue.bytes);
    try t.expectEqualStrings("other first", queue.follow.pending.items[0].text);
    try t.expectEqualStrings("other second", queue.follow.pending.items[1].text);
}

test "queue versions capture only real changes and copy ordered text without ownership leaks" {
    const t = std.testing;
    var queue = Inbox{ .gpa = t.allocator, .io = t.io };
    defer queue.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expect(try queue.snapshotSince(a, 0) == null);
    queue.begin(0);
    defer queue.finish();
    try queue.push(.steer, "first", true);
    try queue.push(.followUp, "last", true);
    const both = (try queue.snapshotSince(a, 0)).?;
    try t.expectEqual(@as(u64, 2), both.revision);
    try t.expectEqualStrings("first", both.pending.steering[0]);
    try t.expectEqualStrings("last", both.pending.followUp[0]);
    try t.expect(try queue.snapshotSince(a, both.revision) == null);
    const batch = (try queue.pop(false)).?;
    defer batch.deinit();
    const follow = (try queue.snapshotSince(a, both.revision)).?;
    try t.expectEqual(@as(usize, 0), follow.pending.steering.len);
    try t.expectEqualStrings("last", follow.pending.followUp[0]);
    try t.expect(queue.abort());
    const cleared = (try queue.snapshotSince(a, follow.revision)).?;
    try t.expectEqual(@as(usize, 0), cleared.pending.followUp.len);
    try t.expectEqualStrings("first", both.pending.steering[0]); // Copies survive queue mutation.
    queue.clear();
    try t.expect(try queue.snapshotSince(a, cleared.revision) == null);
}

test "steering precedes follow-up, drains by mode, clear copies into request memory" {
    const a = std.testing.allocator;
    var queue = Inbox{ .gpa = a, .io = std.testing.io };
    defer queue.deinit();
    queue.begin(0);
    defer queue.finish();
    try queue.push(.followUp, "after", true);
    try queue.push(.steer, "first", true);
    try queue.push(.steer, "second", true);
    queue.setMode(.steer, .all);
    const batch = (try queue.pop(false)).?;
    defer batch.deinit();
    try std.testing.expectEqualStrings("second", batch.items[1].text);
    try std.testing.expect(try queue.pop(false) == null);
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const status = try queue.snapshot(scratch.allocator(), true);
    try std.testing.expectEqualStrings("after", status.followUp[0]);
    try std.testing.expect(try queue.pop(true) == null);
    try std.testing.expectError(error.TurnAlreadyFinished, queue.push(.steer, "too late", true));
}
test "idle queue mode reload refuses active and pending work without changing the revision" {
    const t = std.testing;
    var queue = Inbox{ .gpa = t.allocator, .io = t.io };
    defer queue.deinit();
    const empty_revision = queue.inspect(null).?.revision;
    queue.begin(0);
    defer if (queue.busy()) queue.finish();
    try t.expectError(error.AgentBusy, queue.requireIdleModes());
    try t.expectError(error.AgentBusy, queue.applyIdleModes(.all, .all));
    try t.expectEqual(Mode.@"one-at-a-time", queue.modeFor(.steer));
    try t.expectEqual(Mode.@"one-at-a-time", queue.modeFor(.followUp));
    queue.finish();

    try queue.requireIdleModes();
    try queue.applyIdleModes(.all, .all);
    try t.expectEqual(Mode.all, queue.modeFor(.steer));
    try t.expectEqual(Mode.all, queue.modeFor(.followUp));
    try queue.applyIdleModes(.@"one-at-a-time", null);
    try t.expectEqual(Mode.@"one-at-a-time", queue.modeFor(.steer));
    try t.expectEqual(Mode.all, queue.modeFor(.followUp));
    try t.expectEqual(empty_revision, queue.inspect(null).?.revision);

    try queue.push(.steer, "owned pending control", false);
    const pending_revision = queue.inspect(null).?.revision;
    try t.expectError(error.PendingMessages, queue.requireIdleModes());
    try t.expectError(error.PendingMessages, queue.applyIdleModes(.all, .@"one-at-a-time"));
    try t.expectEqual(Mode.@"one-at-a-time", queue.modeFor(.steer));
    try t.expectEqual(Mode.all, queue.modeFor(.followUp));
    try t.expectEqual(@as(usize, 1), queue.count());
    try t.expectEqual(pending_revision, queue.inspect(null).?.revision);
}

test "abort clears pending input and leaves independent runs reusable" {
    var queue = Inbox{ .gpa = std.testing.allocator, .io = std.testing.io };
    defer queue.deinit();
    queue.begin(0);
    defer queue.finish();
    for (0..64) |_| try queue.push(.steer, "x", true);
    try std.testing.expectError(error.QueueFull, queue.push(.steer, "x", true));
    try std.testing.expect(queue.abort());
    try std.testing.expectEqual(@as(usize, 0), queue.count());
    try std.testing.expectError(error.Aborted, queue.pop(false));
    queue.finish();
    queue.begin(0);
    try std.testing.expect(!queue.aborted());
}

test "retry cancellation may arrive before waiting and does not poison another attempt" {
    var queue = Inbox{ .gpa = std.testing.allocator, .io = std.testing.io };
    defer queue.deinit();
    queue.begin(0);
    defer queue.finish();
    try std.testing.expect(!queue.abortRetry());
    try queue.beginRetry();
    try std.testing.expect(queue.abortRetry());
    try std.testing.expectError(error.RetryCancelled, queue.waitRetry(10));
    try queue.beginRetry();
    try std.testing.expect(queue.abort());
    try std.testing.expectError(error.Aborted, queue.waitRetry(10));
    try std.testing.expect(!queue.retrying.load(.acquire));
}
