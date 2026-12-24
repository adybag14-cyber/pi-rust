//! In-memory numeric provenance. No transcript, identities or costs.
const std = @import("std");
const numeric = @import("usage_evidence.zig");
const Receipt = @import("accounting.zig").OwnedUsageReceipt;
const Allocator = std.mem.Allocator;

pub const Counts = struct {
    assistant: usize = 0,
    toolResult: usize = 0,
    usage: usize = 0,
    compaction: usize = 0,
    branch_summary: usize = 0,
};

pub const Report = struct {
    lineage_complete: bool,
    by_kind: Counts,
    recorded: numeric.Recorded,
};

pub const ReceiptKind = @FieldType(Receipt, "source");

/// Partition of the same retained frontier, not a billing or context view.
/// Missing source lineage remains incomplete in both component reports.
pub const Reconciliation = struct {
    kind: ReceiptKind,
    total: Report,
    matching: numeric.Recorded,
    remaining: numeric.Recorded,
};

const Partition = struct {
    kind: ReceiptKind,
    matching: numeric.Builder = .{},
    remaining: numeric.Builder = .{},
};

fn finishRecorded(builder: numeric.Builder, complete: bool) numeric.Recorded {
    var values = builder.finish();
    if (!complete) {
        inline for (.{ "input", "output", "cache_read", "cache_write", "reasoning", "image_output", "cache_write_1h" }) |name| {
            @field(values, name).complete = false;
        }
    }
    return values;
}

pub const Cursor = struct {
    tail: ?usize = null,
    complete: bool = true,
};

const Selection = struct {
    anchor: ?usize,
    cursor: Cursor,
    adopted_by: ?usize = null,
};

const Node = struct {
    previous: ?usize,
    receipt: Receipt,
};

pub const Prefix = struct {
    source_ordinals: std.ArrayList(usize) = .empty,
    owned: Ledger = .{},

    pub fn deinit(self: *Prefix, a: Allocator) void {
        self.source_ordinals.deinit(a);
        self.owned.deinit(a);
    }

    pub fn takeLedger(self: *Prefix) Ledger {
        const owned = self.owned;
        self.owned = .{};
        return owned;
    }

    pub fn remap(self: *const Prefix, original: Cursor) ?Cursor {
        const source = original.tail orelse return original;
        const ordered = self.source_ordinals.items;
        var lo: usize = 0;
        var hi = ordered.len;
        while (lo < hi) {
            const middle = lo + (hi - lo) / 2;
            if (ordered[middle] < source) lo = middle + 1 else hi = middle;
        }
        if (lo == ordered.len or ordered[lo] != source) return null;
        return .{ .tail = lo, .complete = original.complete };
    }

    pub fn bindAnchor(self: *Prefix, ordinal: usize, original: Cursor) void {
        const admitted = self.remap(original) orelse Cursor{ .complete = false };
        self.owned.anchors.putAssumeCapacityNoClobber(ordinal, admitted);
    }
};

pub const Ledger = struct {
    pub const max_anchors = 2 * numeric.max_entries;

    nodes: std.ArrayList(Node) = .empty,
    anchors: std.AutoHashMapUnmanaged(usize, Cursor) = .empty,
    selected: ?Selection = null,
    first_unbound: ?usize = null,
    detached: bool = false,

    pub fn deinit(self: *Ledger, a: Allocator) void {
        self.nodes.deinit(a);
        self.anchors.deinit(a);
    }

    pub fn copied(self: *const Ledger, a: Allocator) !Ledger {
        var copy: Ledger = .{
            .selected = self.selected,
            .first_unbound = self.first_unbound,
            .detached = self.detached,
        };
        errdefer copy.deinit(a);
        try copy.nodes.appendSlice(a, self.nodes.items);
        try copy.anchors.ensureTotalCapacity(a, self.anchors.count());
        var iter = self.anchors.iterator();
        while (iter.next()) |entry| copy.anchors.putAssumeCapacityNoClobber(entry.key_ptr.*, entry.value_ptr.*);
        return copy;
    }

    pub fn copySelectedPrefix(self: *const Ledger, a: Allocator, selected: Cursor, rows: usize) !Prefix {
        if (!selected.complete or rows == 0 or rows > max_anchors) return error.UnprovenOriginalAncestry;

        var prefix: Prefix = .{};
        errdefer prefix.deinit(a);
        var before = self.nodes.items.len;
        var current = selected.tail;
        while (current) |source_index| {
            if (source_index >= before or prefix.source_ordinals.items.len >= numeric.max_entries) return error.InvalidSession;
            try prefix.source_ordinals.append(a, source_index);
            before = source_index;
            current = self.nodes.items[source_index].previous;
        }
        std.mem.reverse(usize, prefix.source_ordinals.items);
        try prefix.owned.nodes.ensureTotalCapacity(a, prefix.source_ordinals.items.len);
        try prefix.owned.anchors.ensureTotalCapacity(a, @intCast(rows));
        for (prefix.source_ordinals.items, 0..) |source_index, index| {
            prefix.owned.nodes.appendAssumeCapacity(.{
                .previous = if (index == 0) null else index - 1,
                .receipt = self.nodes.items[source_index].receipt,
            });
        }
        return prefix;
    }

    pub fn reserveReceipt(self: *Ledger, a: Allocator) Allocator.Error!void {
        if (self.nodes.items.len < numeric.max_entries) try self.nodes.ensureUnusedCapacity(a, 1);
    }

    pub fn appendReserved(self: *Ledger, prior: Cursor, receipt: Receipt) Cursor {
        if (self.nodes.items.len >= numeric.max_entries) return .{ .tail = prior.tail, .complete = false };
        const index = self.nodes.items.len;
        self.nodes.appendAssumeCapacity(.{ .previous = prior.tail, .receipt = receipt });
        return .{ .tail = index, .complete = prior.complete };
    }

    pub fn append(self: *Ledger, a: Allocator, prior: Cursor, receipt: Receipt) Allocator.Error!Cursor {
        try self.reserveReceipt(a);
        return self.appendReserved(prior, receipt);
    }

    pub fn reserveAnchor(self: *Ledger, a: Allocator, ordinal: usize) Allocator.Error!void {
        if (!self.anchors.contains(ordinal) and self.anchors.count() < max_anchors)
            try self.anchors.ensureTotalCapacity(a, self.anchors.count() + 1);
    }

    pub fn bindReserved(self: *Ledger, ordinal: usize, cursor: Cursor) void {
        if (self.anchors.contains(ordinal)) return;
        if (self.anchors.count() >= max_anchors) {
            self.noteUnbound(ordinal);
            return;
        }
        self.anchors.putAssumeCapacityNoClobber(ordinal, cursor);
    }

    pub fn bind(self: *Ledger, a: Allocator, ordinal: usize, cursor: Cursor) Allocator.Error!void {
        try self.reserveAnchor(a, ordinal);
        self.bindReserved(ordinal, cursor);
    }

    fn noteUnbound(self: *Ledger, ordinal: usize) void {
        self.first_unbound = @min(self.first_unbound orelse ordinal, ordinal);
    }

    pub fn isUnbound(self: *const Ledger, ordinal: usize) bool {
        return if (self.first_unbound) |first| ordinal >= first else false;
    }

    pub fn at(self: *const Ledger, ordinal: usize) ?Cursor {
        return self.anchors.get(ordinal);
    }

    pub fn clearSelected(self: *Ledger) void {
        self.selected = null;
    }

    pub fn retainSelected(self: *Ledger, tip: ?usize, cursor: Cursor) void {
        const admitted: Cursor = if (cursor.tail) |tail|
            if (tail < self.nodes.items.len) cursor else .{ .complete = false }
        else
            cursor;
        self.selected = .{ .anchor = tip, .cursor = admitted };
    }

    pub fn selectedAt(self: *const Ledger, tip: ?usize) ?Cursor {
        const selected = self.selected orelse return null;
        return if (selected.adopted_by == null and tip == selected.anchor) selected.cursor else null;
    }

    pub fn onAppend(self: *Ledger, ordinal: usize, adopted: bool, rejectable: bool) void {
        const selected = self.selected orelse return;
        if (adopted and rejectable) {
            self.selected.?.adopted_by = ordinal;
        } else if (selected.adopted_by == null or !rejectable) {
            self.clearSelected();
        }
    }

    /// Snapshot only the bookkeeping a receipt-free starting input can
    /// change. The caller must prove its exact user/custom suffix first.
    pub const StartingInputMark = struct {
        selected: ?Selection,
        first_unbound: ?usize,
        nodes: usize,
        detached: bool,
    };

    pub fn beforeStartingInput(self: *const Ledger) StartingInputMark {
        return .{
            .selected = self.selected,
            .first_unbound = self.first_unbound,
            .nodes = self.nodes.items.len,
            .detached = self.detached,
        };
    }

    pub fn canDiscardStartingInput(self: *const Ledger, mark: StartingInputMark) bool {
        return self.nodes.items.len == mark.nodes and self.detached == mark.detached;
    }

    pub fn discardStartingInput(self: *Ledger, first: usize, end: usize, mark: StartingInputMark) void {
        std.debug.assert(self.canDiscardStartingInput(mark));
        for (first..end) |ordinal| _ = self.anchors.remove(ordinal);
        self.selected = mark.selected;
        self.first_unbound = mark.first_unbound;
    }

    pub fn discardUsers(self: *Ledger, first: usize, end: usize, restored: ?usize) void {
        for (first..end) |ordinal| _ = self.anchors.remove(ordinal);
        if (self.first_unbound) |lost| {
            if (lost >= first) self.first_unbound = null;
        }
        const selected = self.selected orelse return;
        if (selected.adopted_by) |child| {
            if (child < first) return;
            if (child == first and selected.anchor == restored) {
                self.selected.?.adopted_by = null;
                return;
            }
            self.clearSelected();
        } else if (selected.anchor != restored) {
            self.clearSelected();
        }
    }

    pub fn report(self: *const Ledger, cursor: Cursor) !Report {
        return self.reportFrontier(cursor, null);
    }

    pub fn reconcile(self: *const Ledger, cursor: Cursor, kind: ReceiptKind) !Reconciliation {
        var partition: Partition = .{ .kind = kind };
        const total = try self.reportFrontier(cursor, &partition);
        return .{
            .kind = kind,
            .total = total,
            .matching = finishRecorded(partition.matching, cursor.complete),
            .remaining = finishRecorded(partition.remaining, cursor.complete),
        };
    }

    fn reportFrontier(self: *const Ledger, cursor: Cursor, partition: ?*Partition) !Report {
        var totals: numeric.Builder = .{};
        var kinds: Counts = .{};
        var tip = cursor.tail;
        var before = self.nodes.items.len;
        while (tip) |index| {
            if (index >= before) return error.InvalidSession;
            before = index;
            const node = self.nodes.items[index];
            switch (node.receipt.source) {
                inline else => |source| @field(kinds, @tagName(source)) += 1,
            }
            try totals.addOriginal(node.receipt.sample);
            if (partition) |split| {
                if (node.receipt.source == split.kind)
                    try split.matching.addOriginal(node.receipt.sample)
                else
                    try split.remaining.addOriginal(node.receipt.sample);
            }
            tip = node.previous;
        }
        return .{ .lineage_complete = cursor.complete, .by_kind = kinds, .recorded = finishRecorded(totals, cursor.complete) };
    }
};
