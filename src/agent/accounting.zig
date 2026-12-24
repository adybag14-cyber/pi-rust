//! Secret-free whole-file usage accounting. No paths, labels, messages,
//! model arguments, extension data or user-supplied strings in the default
//! output. Model grouping is opt-in: identifiers can themselves be private.
const std = @import("std");
const usage_types = @import("../ai/usage.zig");
const Usage = usage_types.Usage;
const Cost = usage_types.Cost;
const numeric_evidence = @import("usage_evidence.zig");
const Value = std.json.Value;

pub const Tokens = struct {
    input: u64 = 0,
    output: u64 = 0,
    cacheRead: u64 = 0,
    cacheWrite: u64 = 0,
    total: u64 = 0,
};

pub const Basis = enum { unknown, estimated, reported, mixed };
pub const Totals = struct {
    tokens: Tokens = .{},
    usageRecords: usize = 0,
    usageComplete: bool = true,
    cost: Value = .null,
    costRecords: usize = 0,
    providerBilledRecords: usize = 0,
    costBasis: Basis = .unknown,

    pub fn add(self: *Totals, usage: ?Usage) void {
        const u = usage orelse {
            self.usageComplete = false;
            return;
        };
        self.usageRecords += 1;
        inline for (.{ "input", "output", "cacheRead", "cacheWrite" }) |key| {
            const increment = @field(u, key);
            @field(self.tokens, key) +|= increment;
            self.tokens.total = std.math.add(u64, self.tokens.total, increment) catch blk: {
                self.usageComplete = false;
                break :blk std.math.maxInt(u64);
            };
        }
        const charge = u.cost orelse return;
        self.costRecords += 1;
        if (charge.totalFromProvider) self.providerBilledRecords += 1;
        const prev: f64 = if (self.cost == .float) self.cost.float else 0;
        self.cost = .{ .float = prev + charge.total };
    }

    /// Cost can be zero only when all prices are present and really sum to
    /// zero. Never serialize an infinite or partially known aggregate.
    pub fn finish(self: *Totals) void {
        if (!self.usageComplete or self.costRecords != self.usageRecords or self.cost == .null or !std.math.isFinite(self.cost.float)) {
            self.cost = .null;
            self.costBasis = .unknown;
            return;
        }
        self.costBasis = if (self.providerBilledRecords == 0) .estimated else if (self.providerBilledRecords == self.costRecords) .reported else .mixed;
    }
};

pub const Source = enum { assistant, toolResult, usage, compaction, branch_summary };
const Counts = struct {
    assistant: usize = 0,
    toolResult: usize = 0,
    usage: usize = 0,
    compaction: usize = 0,
    branch_summary: usize = 0,
};

pub const Group = struct {
    provider: ?[]const u8,
    api: ?[]const u8,
    model: ?[]const u8,
    byKind: Counts = .{},
    totals: Totals = .{},
};

/// First occurrence order. Identifiers survive parser resets, further
/// prompts and teardown of the source session. No message bodies retained.
pub const Models = struct {
    memory: std.heap.ArenaAllocator,
    groups: []const Group,

    pub fn deinit(self: *Models) void {
        self.memory.deinit();
        self.* = undefined;
    }

    pub fn jsonStringify(self: Models, out: *std.json.Stringify) !void {
        try out.write(self.groups);
    }
};

fn fromRow(row: Value, key: []const u8) ?[]const u8 {
    const v = row.object.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn label(raw: ?[]const u8) []const u8 {
    const text = raw orelse return "";
    return if (@import("session.zig").validLabel(text)) text else "";
}

const max_model_groups = 256;

pub const Builder = struct {
    memory: std.heap.ArenaAllocator,
    indices: std.StringHashMapUnmanaged(usize) = .empty,
    groups: std.ArrayList(Group) = .empty,

    pub fn init(a: std.mem.Allocator) Builder {
        return .{ .memory = std.heap.ArenaAllocator.init(a) };
    }

    pub fn add(self: *Builder, source: Source, u: ?Usage, vendor: ?[]const u8, flavor: ?[]const u8, id: ?[]const u8) !void {
        _ = try self.addIndexed(source, u, vendor, flavor, id);
    }

    fn addIndexed(self: *Builder, source: Source, u: ?Usage, vendor: ?[]const u8, flavor: ?[]const u8, id: ?[]const u8) !usize {
        const provider = label(vendor);
        const api = label(flavor);
        const model = label(id);
        // validLabel disallows NUL and caps each component at 256 bytes.
        // Do not combine e.g. "x/y", "z" with "x", "y/z".
        var buf: [3 * 256 + 2]u8 = undefined;
        const key = try std.fmt.bufPrint(&buf, "{s}\x00{s}\x00{s}", .{ provider, api, model });
        const i = self.indices.get(key) orelse blk: {
            const n = self.groups.items.len;
            if (n >= max_model_groups) return error.TooManyUsageModels;
            const a = self.memory.allocator();
            const owned = try a.dupe(u8, key);
            try self.groups.append(a, .{
                .provider = if (provider.len != 0) owned[0..provider.len] else null,
                .api = if (api.len != 0) owned[provider.len + 1 ..][0..api.len] else null,
                .model = if (model.len != 0) owned[owned.len - model.len ..] else null,
            });
            try self.indices.put(a, owned, n);
            break :blk n;
        };
        const group = &self.groups.items[i];
        switch (source) {
            inline else => |kind| @field(group.byKind, @tagName(kind)) += 1,
        }
        group.totals.add(u);
        return i;
    }

    /// Move the allocation owner; do not reuse this builder afterwards.
    pub fn finish(self: *Builder) Models {
        for (self.groups.items) |*group| group.totals.finish();
        const result: Models = .{ .memory = self.memory, .groups = self.groups.items };
        self.* = undefined;
        return result;
    }
};

const GroupChargeCeiling = struct {
    exact_sum: ChargeUnits = 0,
    has_only_finite_nonnegative_amounts: bool = true,
    above_ceiling: bool = false,
};

/// Explicit stored-branch evidence keeps the original rounding and output
/// shape, but never reports a finite cost for an exact sum above the ceiling.
pub const BranchModelBuilder = struct {
    grouped: Builder,
    // Indexed only by the existing capped group table. No extra allocations.
    ceilings: [max_model_groups]GroupChargeCeiling = undefined,

    pub fn init(a: std.mem.Allocator) BranchModelBuilder {
        return .{ .grouped = Builder.init(a) };
    }

    pub fn deinit(self: *BranchModelBuilder) void {
        self.grouped.memory.deinit();
        self.* = undefined;
    }

    pub fn add(self: *BranchModelBuilder, source: Source, u: ?Usage, vendor: ?[]const u8, flavor: ?[]const u8, id: ?[]const u8) !void {
        const old_count = self.grouped.groups.items.len;
        const i = try self.grouped.addIndexed(source, u, vendor, flavor, id);
        if (i == old_count) self.ceilings[i] = .{};
        const charge = (if (u) |usage| usage.cost else null) orelse return;
        const check = &self.ceilings[i];
        if (!std.math.isFinite(charge.total) or charge.total < 0) {
            // Malformed amounts are a separate policy; do not reinterpret them here.
            check.has_only_finite_nonnegative_amounts = false;
            return;
        }
        if (!check.has_only_finite_nonnegative_amounts or check.above_ceiling) return;
        check.above_ceiling = !accumulateChargeUnits(&check.exact_sum, chargeUnits(charge.total));
    }

    pub fn finish(self: *BranchModelBuilder) Models {
        for (self.grouped.groups.items, self.ceilings[0..self.grouped.groups.items.len]) |*group, check| {
            if (!check.has_only_finite_nonnegative_amounts) continue;
            if (check.above_ceiling) {
                group.totals.cost = .null;
            } else if (group.totals.usageComplete and group.totals.costRecords == group.totals.usageRecords and
                group.totals.cost == .float and group.totals.cost.float == std.math.inf(f64))
            {
                group.totals.cost = .{ .float = roundedFiniteCharge(check.exact_sum) };
            }
        }
        const result = self.grouped.finish();
        self.* = undefined;
        return result;
    }
};

pub const ArchiveUsageScope = union(enum) {
    whole_file,
    ancestry: []const u8,
};

pub const ArchiveUsageOptions = struct {
    scope: ArchiveUsageScope,
    origin: enum { unspecified, caller_declared_independent_pi } = .unspecified,
};

pub const ArchiveChargeEvidence = struct {
    unknown_receipts: usize = 0,
    legacy_unclassified_receipts: usize = 0,
    reported_receipts: usize = 0,
    estimated_receipts: usize = 0,
    complete: bool = false,
    /// Only a complete, explicitly tagged stored aggregate. Never a bill.
    total: ?f64 = null,
};

pub const SuppliedPiCacheZeros = struct {
    cache_read_entries: usize = 0,
    cache_write_entries: usize = 0,
};

pub const ArchiveUsageEvidence = struct {
    pub const max_receipts = numeric_evidence.max_entries;

    by_kind: Counts,
    recorded: numeric_evidence.Recorded,
    charges: ArchiveChargeEvidence,
    /// Literal zero fields in caller-declared independent Pi bytes, not
    /// verified provenance and never promoted into normalized token totals.
    supplied_pi_cache_zeros: ?SuppliedPiCacheZeros,
};

const StoredChargeKind = enum { unknown, legacy_unclassified, reported, estimated };

fn storedChargeKind(raw_usage: Value, charge: Cost) StoredChargeKind {
    if (raw_usage != .object) return .unknown;
    const raw = raw_usage.object.get("cost") orelse return .unknown;
    if (raw != .object) return .unknown;
    if (raw.object.get("totalFromProvider")) |marker| {
        if (marker != .bool) return .unknown;
    }
    if (raw.object.get("estimateSource")) |marker| {
        if (marker != .string or charge.totalFromProvider or charge.estimateSource == null) return .unknown;
    }
    if (charge.totalFromProvider) return .reported;
    if (charge.estimateSource != null) return .estimated;
    return .legacy_unclassified;
}

// Measure admitted nonnegative binary64 prices in units of 2^-1074.
// The maximum finite value has a 53-bit significand shifted by 2045.
const ChargeUnits = u2098;
const ceiling_units = chargeUnits(std.math.floatMax(f64));

fn chargeUnits(amount: f64) ChargeUnits {
    std.debug.assert(std.math.isFinite(amount) and amount >= 0);
    const bits: u64 = @bitCast(amount);
    const fraction: u52 = @truncate(bits);
    const exponent: u11 = @truncate(bits >> 52);
    if (exponent == 0) return fraction; // Includes either signed zero.
    const significand = (@as(u53, 1) << 52) | @as(u53, fraction);
    const shift: u12 = @intCast(exponent - 1);
    return @as(ChargeUnits, significand) << shift;
}

fn accumulateChargeUnits(sum: *ChargeUnits, increment: ChargeUnits) bool {
    if (increment > ceiling_units - sum.*) return false;
    sum.* += increment;
    return true;
}

// The exact accumulator is bounded by the largest finite binary64 value.
// Keep a rounded significand in units of the low bit of that exponent.
fn roundedFiniteCharge(units: ChargeUnits) f64 {
    std.debug.assert(units <= ceiling_units);
    const bits: u12 = @bitSizeOf(ChargeUnits) - @clz(units);
    const shift = bits -| 53;
    var significand: u54 = @intCast(units >> shift);
    if (shift != 0) {
        const midpoint = @as(ChargeUnits, 1) << (shift - 1);
        const lower = units - (@as(ChargeUnits, significand) << shift);
        if (lower > midpoint or (lower == midpoint and (significand & 1) != 0))
            significand += 1;
    }
    if (significand < (@as(u54, 1) << 52)) return @bitCast(@as(u64, significand));

    var exponent = @as(u64, shift) + 1;
    if (significand == (@as(u54, 1) << 53)) {
        significand >>= 1;
        exponent += 1;
    }
    std.debug.assert(exponent < 2047);
    const fraction: u52 = @truncate(significand);
    return @bitCast((exponent << 52) | @as(u64, fraction));
}

const ArchiveCharges = struct {
    result: ArchiveChargeEvidence = .{},
    sum: f64 = 0,
    exact_sum: ChargeUnits = 0,
    overflowed: bool = false,

    fn add(self: *ArchiveCharges, usage: ?Usage, raw: Value) void {
        const charge = (if (usage) |valid| valid.cost else null) orelse {
            self.result.unknown_receipts += 1;
            return;
        };
        switch (storedChargeKind(raw, charge)) {
            .unknown => {
                self.result.unknown_receipts += 1;
                return;
            },
            .legacy_unclassified => {
                self.result.legacy_unclassified_receipts += 1;
                return;
            },
            .reported => self.result.reported_receipts += 1,
            .estimated => self.result.estimated_receipts += 1,
        }
        if (self.overflowed) return;
        // Only the exact bound decides whether this aggregate is representable.
        // Keep counting exact units after the sequential f64 sum overflows.
        if (!accumulateChargeUnits(&self.exact_sum, chargeUnits(charge.total))) {
            self.overflowed = true;
            return;
        }
        if (std.math.isFinite(self.sum)) self.sum += charge.total;
    }

    fn finish(self: ArchiveCharges, eligible: usize) ArchiveChargeEvidence {
        var result = self.result;
        result.complete = eligible != 0 and result.reported_receipts + result.estimated_receipts == eligible and !self.overflowed;
        if (result.complete) {
            result.total = if (std.math.isFinite(self.sum)) self.sum else roundedFiniteCharge(self.exact_sum);
        }
        return result;
    }
};

fn hasZigMarker(row: Value) bool {
    for (row.object.keys()) |key| {
        if (std.mem.startsWith(u8, key, "piZig")) return true;
    }
    return false;
}

fn literalZero(obj: Value, key: []const u8) bool {
    if (obj != .object) return false;
    const value = obj.object.get(key) orelse return false;
    return value == .integer and value.integer == 0;
}

pub const ArchiveEvidenceBuilder = struct {
    options: ArchiveUsageOptions,
    by_kind: Counts = .{},
    recorded: numeric_evidence.Builder = .{},
    charges: ArchiveCharges = .{},
    pi_zeros: SuppliedPiCacheZeros = .{},

    fn add(self: *ArchiveEvidenceBuilder, comptime source: Source, usage: ?Usage, raw: Value, row: Value, outer: ?Value) !void {
        try self.recorded.add(usage);
        @field(self.by_kind, @tagName(source)) += 1;
        self.charges.add(usage, raw);
        if (usage == null or self.options.origin != .caller_declared_independent_pi or hasZigMarker(row)) return;
        if (outer) |wrapper| {
            if (hasZigMarker(wrapper)) return;
        }
        if (literalZero(raw, "cacheRead")) self.pi_zeros.cache_read_entries += 1;
        if (literalZero(raw, "cacheWrite")) self.pi_zeros.cache_write_entries += 1;
    }

    pub fn finish(self: ArchiveEvidenceBuilder) ArchiveUsageEvidence {
        return .{
            .by_kind = self.by_kind,
            .recorded = self.recorded.finish(),
            .charges = self.charges.finish(self.recorded.eligible),
            .supplied_pi_cache_zeros = if (self.options.origin == .caller_declared_independent_pi) self.pi_zeros else null,
        };
    }
};

/// One original admitted receipt, with no price or source identifiers.
pub const OwnedUsageReceipt = struct {
    source: Source,
    sample: ?numeric_evidence.Original = null,
};

const ReceiptSinks = struct {
    groups: ?*Builder = null,
    evidence: ?*ArchiveEvidenceBuilder = null,
    owned: ?*?OwnedUsageReceipt = null,
};

/// Reuse the raw Pi receipt classifier on an already admitted source row.
pub fn piOriginalUsageReceipt(row: Value, kind: []const u8) !?OwnedUsageReceipt {
    var receipt: ?OwnedUsageReceipt = null;
    var accounting: File = .{ .format = .pi };
    try accounting.recordRow(row, kind, .{ .owned = &receipt });
    return receipt;
}

pub const File = struct {
    format: enum { native, pi } = .native,
    scope: enum { whole_file, ancestry } = .whole_file,
    entries: usize = 0,
    projectionEntries: usize = 0,
    byKind: Counts = .{},
    totals: Totals = .{},

    pub fn record(self: *File, row: Value, kind: []const u8) !void {
        return self.recordWithModels(row, kind, null);
    }

    pub fn recordWithModels(self: *File, row: Value, kind: []const u8, groups: ?*Builder) !void {
        return self.recordWithEvidence(row, kind, groups, null);
    }

    pub fn recordWithEvidence(self: *File, row: Value, kind: []const u8, groups: ?*Builder, evidence: ?*ArchiveEvidenceBuilder) !void {
        return self.recordRow(row, kind, .{ .groups = groups, .evidence = evidence });
    }

    fn recordRow(self: *File, row: Value, kind: []const u8, sinks: ReceiptSinks) !void {
        self.entries += 1;
        if (self.format == .native) {
            if (!std.mem.eql(u8, kind, "message")) return error.UnsupportedSession;
            if (try isProjection(row)) {
                self.projectionEntries += 1;
                return;
            }
            return self.message(sinks, row, null);
        }
        if (std.mem.eql(u8, kind, "message")) return self.message(sinks, row.object.get("message") orelse return error.InvalidSession, row);
        if (std.mem.eql(u8, kind, "usage")) return self.add(sinks, .usage, row, null);
        if (!hasUsage(row)) return;
        if (std.mem.eql(u8, kind, "compaction")) return self.add(sinks, .compaction, row, null);
        if (std.mem.eql(u8, kind, "branch_summary")) return self.add(sinks, .branch_summary, row, null);
        // Extensions are not authoritative accounting rows.
    }

    fn isProjection(row: Value) !bool {
        const tag = row.object.get("piZigEntryKind") orelse return false;
        if (tag != .string) return error.InvalidSession;
        const kind = std.meta.stringToEnum(@import("session.zig").EntryKind, tag.string) orelse return error.InvalidSession;
        return kind != .message;
    }

    fn hasUsage(row: Value) bool {
        return (row.object.get("usage") orelse Value.null) != .null;
    }

    fn message(self: *File, sinks: ReceiptSinks, row: Value, outer: ?Value) !void {
        if (row != .object) return error.InvalidSession;
        const role = row.object.get("role") orelse return error.InvalidSession;
        if (role != .string) return error.InvalidSession;
        if (std.mem.eql(u8, role.string, "assistant")) return self.add(sinks, .assistant, row, outer);
        if (std.mem.eql(u8, role.string, if (self.format == .native) "tool" else "toolResult") and hasUsage(row)) return self.add(sinks, .toolResult, row, outer);
    }

    fn add(self: *File, sinks: ReceiptSinks, comptime source: Source, row: Value, outer: ?Value) !void {
        @field(self.byKind, @tagName(source)) += 1;
        const known = row.object.get("piZigUsageKnown") orelse Value{ .bool = true };
        const priced = row.object.get("piZigCostKnown") orelse Value{ .bool = true };
        if (known != .bool or priced != .bool) return error.InvalidSession;
        const raw = row.object.get("usage");
        var u = if (known.bool) Usage.parse(raw, .pi) else null;
        if (!priced.bool) if (u) |*v| {
            v.cost = null;
        };
        self.totals.add(u);
        if (sinks.groups) |collector| try collector.add(source, u, fromRow(row, "provider"), fromRow(row, "api"), fromRow(row, "model"));
        if (sinks.evidence == null and sinks.owned == null) return;
        if (self.format == .pi) {
            if (try isProjection(row)) return;
            if (outer) |wrapper| {
                if (try isProjection(wrapper)) return;
            }
        }
        const fields = raw orelse Value.null;
        if (sinks.evidence) |observer| try observer.add(source, u, fields, row, outer);
        if (sinks.owned) |owned| {
            // These dedicated Pi record types carry their own numeric
            // object. Message counters can be a normalized Zig export.
            const zero: numeric_evidence.KnownZeros = if (outer == null and
                (source == .usage or source == .compaction or source == .branch_summary) and !hasZigMarker(row))
                .{
                    .input = literalZero(fields, "input"),
                    .output = literalZero(fields, "output"),
                    .cache_read = literalZero(fields, "cacheRead"),
                    .cache_write = literalZero(fields, "cacheWrite"),
                }
            else
                .{};
            owned.* = .{ .source = source, .sample = if (u) |usage| numeric_evidence.Original.fromUsage(usage, zero) else null };
        }
    }
};

test "archive charge evidence withholds rounded finite overflow in either order" {
    const t = std.testing;
    const ceiling = std.math.floatMax(f64);
    const Fixture = struct {
        fn row(comptime amount: []const u8) []const u8 {
            return "{\"type\":\"message\",\"role\":\"assistant\",\"usage\":{\"input\":1,\"output\":1,\"cost\":{\"input\":" ++ amount ++
                ",\"output\":0,\"cacheRead\":0,\"cacheWrite\":0,\"total\":" ++ amount ++ ",\"totalFromProvider\":true}}}";
        }
    };
    const small = Fixture.row("1");
    const zero = Fixture.row("0");
    const largest = Fixture.row("1.7976931348623157e308");
    const half = Fixture.row("8.988465674311579e307");
    const cases = [_]struct { rows: [2][]const u8, total: ?f64 }{
        .{ .rows = .{ small, largest }, .total = null },
        .{ .rows = .{ largest, small }, .total = null },
        .{ .rows = .{ largest, zero }, .total = ceiling },
        .{ .rows = .{ zero, largest }, .total = ceiling },
        .{ .rows = .{ half, half }, .total = ceiling },
    };

    for (cases) |scenario| {
        var accounting: File = .{};
        var evidence: ArchiveEvidenceBuilder = .{ .options = .{ .scope = .whole_file } };
        for (scenario.rows) |raw| {
            const parsed = try std.json.parseFromSlice(Value, t.allocator, raw, .{});
            defer parsed.deinit();
            try accounting.recordWithEvidence(parsed.value, "message", null, &evidence);
        }

        const observed = evidence.finish();
        try t.expectEqual(@as(usize, 2), observed.by_kind.assistant);
        try t.expectEqual(@as(usize, 2), observed.charges.reported_receipts);
        try t.expectEqual(@as(usize, 0), observed.charges.estimated_receipts);
        try t.expectEqual(@as(usize, 0), observed.charges.unknown_receipts);
        try t.expectEqual(@as(usize, 0), observed.charges.legacy_unclassified_receipts);
        try t.expectEqual(scenario.total != null, observed.charges.complete);
        try t.expectEqual(scenario.total, observed.charges.total);

        // The legacy report still rounds these inputs to the finite ceiling.
        accounting.totals.finish();
        try t.expectEqual(Basis.reported, accounting.totals.costBasis);
        try t.expectEqual(@as(usize, 2), accounting.totals.costRecords);
        try t.expect(accounting.totals.cost == .float);
        try t.expectEqual(ceiling, accounting.totals.cost.float);
    }
}

test "archive charge evidence checks the exact aggregate before rounded reporting" {
    const t = std.testing;
    const ceiling = std.math.floatMax(f64);
    const least: f64 = @bitCast(@as(u64, 1));
    const Fixture = struct {
        fn row(comptime amount: []const u8) []const u8 {
            return "{\"type\":\"message\",\"role\":\"assistant\",\"usage\":{\"input\":1,\"output\":1,\"cost\":{\"input\":" ++ amount ++
                ",\"output\":0,\"cacheRead\":0,\"cacheWrite\":0,\"total\":" ++ amount ++ ",\"totalFromProvider\":true}}}";
        }
    };
    const one = Fixture.row("1");
    const zero = Fixture.row("0");
    const half = Fixture.row("8.988465674311579e307");
    const smallest = Fixture.row("5e-324");
    const middle = Fixture.row("0.5");
    const cases = [_]struct { rows: [3][]const u8, evidence_total: ?f64, legacy_total: f64 }{
        // An exact half plus 1 rounds back to that half before the next row.
        .{ .rows = .{ half, one, half }, .evidence_total = null, .legacy_total = ceiling },
        .{ .rows = .{ half, half, one }, .evidence_total = null, .legacy_total = ceiling },
        .{ .rows = .{ one, half, half }, .evidence_total = null, .legacy_total = ceiling },
        .{ .rows = .{ half, smallest, half }, .evidence_total = null, .legacy_total = ceiling },
        .{ .rows = .{ half, zero, half }, .evidence_total = ceiling, .legacy_total = ceiling },
        // In-range totals still use the prior rounded numeric output.
        .{ .rows = .{ one, smallest, zero }, .evidence_total = 1, .legacy_total = 1 },
        .{ .rows = .{ zero, zero, smallest }, .evidence_total = least, .legacy_total = least },
        .{ .rows = .{ middle, one, middle }, .evidence_total = 2, .legacy_total = 2 },
        .{ .rows = .{ zero, zero, zero }, .evidence_total = 0, .legacy_total = 0 },
    };
    for (cases) |scenario| {
        var accounting: File = .{};
        var evidence: ArchiveEvidenceBuilder = .{ .options = .{ .scope = .whole_file } };
        for (scenario.rows) |raw| {
            const parsed = try std.json.parseFromSlice(Value, t.allocator, raw, .{});
            defer parsed.deinit();
            try accounting.recordWithEvidence(parsed.value, "message", null, &evidence);
        }

        const observed = evidence.finish();
        try t.expectEqual(@as(usize, 3), observed.by_kind.assistant);
        try t.expectEqual(@as(usize, 3), observed.charges.reported_receipts);
        try t.expectEqual(@as(usize, 0), observed.charges.estimated_receipts);
        try t.expectEqual(@as(usize, 0), observed.charges.unknown_receipts);
        try t.expectEqual(@as(usize, 0), observed.charges.legacy_unclassified_receipts);
        try t.expectEqual(scenario.evidence_total != null, observed.charges.complete);
        try t.expectEqual(scenario.evidence_total, observed.charges.total);

        accounting.totals.finish();
        try t.expectEqual(Basis.reported, accounting.totals.costBasis);
        try t.expectEqual(@as(usize, 3), accounting.totals.costRecords);
        try t.expect(accounting.totals.cost == .float);
        try t.expectEqual(scenario.legacy_total, accounting.totals.cost.float);
    }
}

test "archive charge evidence recovers finite totals after intermediate rounded overflow" {
    const t = std.testing;
    const FixtureReceipt = struct {
        raw: []const u8,
        bits: ?u64,

        fn reported(comptime amount: []const u8, bits: u64) @This() {
            return .{
                .raw = "{\"type\":\"message\",\"role\":\"assistant\",\"usage\":{\"input\":1,\"output\":1,\"cost\":{\"input\":" ++ amount ++
                    ",\"output\":0,\"cacheRead\":0,\"cacheWrite\":0,\"total\":" ++ amount ++ ",\"totalFromProvider\":true}}}",
                .bits = bits,
            };
        }

        fn record(receipt: @This(), accounting: *File, evidence: *ArchiveEvidenceBuilder) !void {
            const parsed = try std.json.parseFromSlice(Value, t.allocator, receipt.raw, .{});
            defer parsed.deinit();
            const parsed_usage = Usage.parse(parsed.value.object.get("usage"), .pi).?;
            if (receipt.bits) |want| {
                try t.expectEqual(want, @as(u64, @bitCast(parsed_usage.cost.?.total)));
            } else {
                try t.expect(parsed_usage.cost == null);
            }
            try accounting.recordWithEvidence(parsed.value, "message", null, evidence);
        }
    };
    const near_two = FixtureReceipt.reported("1.7976931348623153e+308", 0x7feffffffffffffd);
    const near_four = FixtureReceipt.reported("1.7976931348623149e+308", 0x7feffffffffffffb);
    const near_six = FixtureReceipt.reported("1.7976931348623145e+308", 0x7feffffffffffff9);
    const half_ulp = FixtureReceipt.reported("9.9792015476736e+291", 0x7c90000000000000);
    const five_eighths_ulp = FixtureReceipt.reported("1.2474001934591999e+292", 0x7c94000000000000);
    const one_and_half_ulps = FixtureReceipt.reported("2.9937604643020797e+292", 0x7ca8000000000000);
    const smallest = FixtureReceipt.reported("5e-324", 1);
    const zero = FixtureReceipt.reported("0", 0);
    const missing: FixtureReceipt = .{
        .raw = "{\"type\":\"message\",\"role\":\"assistant\",\"usage\":{\"input\":1,\"output\":1}}",
        .bits = null,
    };
    const cases = [_]struct { rows: []const FixtureReceipt, want: u64, at_ceiling: bool = false }{
        .{ .rows = &.{ near_two, half_ulp, one_and_half_ulps }, .want = 0x7fefffffffffffff, .at_ceiling = true },
        .{ .rows = &.{ near_six, half_ulp, one_and_half_ulps, one_and_half_ulps, one_and_half_ulps }, .want = 0x7feffffffffffffe },
        // These aggregates require rounding rather than simply truncating or clamping.
        .{ .rows = &.{ near_two, five_eighths_ulp, five_eighths_ulp, half_ulp }, .want = 0x7fefffffffffffff },
        .{ .rows = &.{ near_four, half_ulp, one_and_half_ulps, one_and_half_ulps }, .want = 0x7feffffffffffffe },
    };
    for (cases) |scenario| {
        for ([_]bool{ false, true }) |reversed| {
            var file: File = .{};
            var evidence: ArchiveEvidenceBuilder = .{ .options = .{ .scope = .whole_file } };
            for (0..scenario.rows.len) |ordinal| {
                const index = if (reversed) scenario.rows.len - 1 - ordinal else ordinal;
                try scenario.rows[index].record(&file, &evidence);
            }
            const observed = evidence.finish();
            try t.expectEqual(scenario.rows.len, observed.by_kind.assistant);
            try t.expectEqual(scenario.rows.len, observed.charges.reported_receipts);
            try t.expectEqual(@as(usize, 0), observed.charges.unknown_receipts);
            try t.expectEqual(@as(usize, 0), observed.charges.estimated_receipts);
            try t.expectEqual(@as(usize, 0), observed.charges.legacy_unclassified_receipts);
            try t.expect(observed.charges.complete);
            try t.expectEqual(scenario.want, @as(u64, @bitCast(observed.charges.total.?)));
            try t.expectEqual(@as(?u64, @intCast(scenario.rows.len)), observed.recorded.input.subtotal.tokens);
            try t.expectEqual(@as(?u64, @intCast(scenario.rows.len)), observed.recorded.output.subtotal.tokens);

            var legacy = file.totals;
            legacy.finish();
            try t.expectEqual(@as(u64, @intCast(2 * scenario.rows.len)), legacy.tokens.total);
            if (reversed) {
                try t.expect(legacy.cost == .float and legacy.costBasis == .reported);
                try t.expectEqual(scenario.want, @as(u64, @bitCast(legacy.cost.float)));
            } else {
                try t.expect(legacy.cost == .null and legacy.costBasis == .unknown);
            }

            if (scenario.at_ceiling) {
                var unknown_file = file;
                var unknown_evidence = evidence;
                try missing.record(&unknown_file, &unknown_evidence);
                const unknown = unknown_evidence.finish();
                try t.expectEqual(@as(usize, 1), unknown.charges.unknown_receipts);
                try t.expectEqual(scenario.rows.len, unknown.charges.reported_receipts);
                try t.expect(!unknown.charges.complete and unknown.charges.total == null);

                // The exact sum must still advance after a rounded overflow.
                try smallest.record(&file, &evidence);
                try zero.record(&file, &evidence);
                const outside = evidence.finish();
                try t.expectEqual(scenario.rows.len + 2, outside.charges.reported_receipts);
                try t.expectEqual(@as(usize, 0), outside.charges.unknown_receipts);
                try t.expect(!outside.charges.complete and outside.charges.total == null);
            }
        }
    }

    // Finite chronological sums must not be replaced by exact rounding.
    const unit = FixtureReceipt.reported("1", 0x3ff0000000000000);
    const half_unit_ulp = FixtureReceipt.reported("1.1102230246251565e-16", 0x3ca0000000000000);
    const finite_rows = [_]FixtureReceipt{ unit, half_unit_ulp, half_unit_ulp };
    for ([_]bool{ false, true }) |reversed| {
        var finite_file: File = .{};
        var finite_evidence: ArchiveEvidenceBuilder = .{ .options = .{ .scope = .whole_file } };
        for (0..finite_rows.len) |ordinal| {
            const index = if (reversed) finite_rows.len - 1 - ordinal else ordinal;
            try finite_rows[index].record(&finite_file, &finite_evidence);
        }

        const expected: u64 = if (reversed) 0x3ff0000000000001 else 0x3ff0000000000000;
        const observed = finite_evidence.finish();
        try t.expect(observed.charges.complete);
        try t.expectEqual(@as(usize, 3), observed.charges.reported_receipts);
        try t.expectEqual(expected, @as(u64, @bitCast(observed.charges.total.?)));

        finite_file.totals.finish();
        try t.expect(finite_file.totals.cost == .float and finite_file.totals.costBasis == .reported);
        try t.expectEqual(expected, @as(u64, @bitCast(finite_file.totals.cost.float)));
    }
}

test "component totals remain conservative on missing values and overflow" {
    var t: Totals = .{};
    t.add(.{ .input = 3, .output = 4, .cacheRead = 9, .totalTokens = 999, .cost = .{ .total = 0.5 } });
    t.add(.{ .output = 1, .cost = .{ .total = 0.1, .totalFromProvider = true } });
    t.finish();
    try std.testing.expectEqual(17, t.tokens.total);
    try std.testing.expectEqual(Basis.mixed, t.costBasis);
    t.add(null);
    t.finish();
    try std.testing.expect(!t.usageComplete);
    try std.testing.expect(t.cost == .null);
    var full: Totals = .{};
    full.add(.{ .input = std.math.maxInt(u64), .output = 1, .cost = .{ .total = 0.0 } });
    full.finish();
    try std.testing.expectEqual(std.math.maxInt(u64), full.tokens.total);
    try std.testing.expect(!full.usageComplete);
    try std.testing.expect(full.cost == .null);
}

test "model usage grouping preserves tuple boundaries, unknowns and owned identities" {
    const t = std.testing;
    var builder = Builder.init(t.allocator);
    var moved = false;
    defer if (!moved) builder.memory.deinit();
    var name = [_]u8{'z'};
    try builder.add(.assistant, .{ .input = 2, .cost = .{ .total = 4 } }, "x/y", "mock", &name);
    name[0] = 'q';
    try builder.add(.usage, .{ .input = 9 }, "x", "mock", "y/z");
    try builder.add(.toolResult, .{ .output = 3, .cost = .{ .total = 6 } }, "x/y", "mock", "z");
    try builder.add(.compaction, null, null, "\x1b[0m", " ");
    try builder.add(.branch_summary, .{ .output = 3 }, null, null, null);
    var result = builder.finish();
    moved = true;
    defer result.deinit();
    try t.expectEqual(3, result.groups.len);
    const first = result.groups[0];
    try t.expectEqualStrings("z", first.model.?);
    try t.expectEqual(5, first.totals.tokens.total);
    try t.expectEqual(10.0, first.totals.cost.float);
    try t.expectEqual(1, first.byKind.toolResult);
    try t.expectEqual(9, result.groups[1].totals.tokens.total);
    const unknown = result.groups[2];
    try t.expect(unknown.model == null and unknown.api == null and unknown.provider == null);
    try t.expectEqual(3, unknown.totals.tokens.total);
    try t.expect(!unknown.totals.usageComplete);
    try t.expect(unknown.totals.cost == .null);
}

test "a hostile file cannot expand the optional identity report indefinitely" {
    var builder = Builder.init(std.testing.allocator);
    defer builder.memory.deinit();
    var buf: [8]u8 = undefined;
    for (0..256) |i| try builder.add(.assistant, null, null, null, try std.fmt.bufPrint(&buf, "{d}", .{i}));
    try builder.add(.assistant, null, null, null, "255");
    try std.testing.expectError(error.TooManyUsageModels, builder.add(.assistant, null, null, null, "256"));
}
