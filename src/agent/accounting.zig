//! Secret-free whole-file usage accounting. No paths, labels, messages,
//! model arguments, extension data or user-supplied strings in the output.
const std = @import("std");
const Usage = @import("../ai/usage.zig").Usage;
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

const Source = enum { assistant, toolResult, usage, compaction, branch_summary };

pub const File = struct {
    format: enum { native, pi } = .native,
    scope: enum { whole_file } = .whole_file,
    entries: usize = 0,
    projectionEntries: usize = 0,
    byKind: struct {
        assistant: usize = 0,
        toolResult: usize = 0,
        usage: usize = 0,
        compaction: usize = 0,
        branch_summary: usize = 0,
    } = .{},
    totals: Totals = .{},

    pub fn record(self: *File, row: Value, kind: []const u8) !void {
        self.entries += 1;
        if (self.format == .native) {
            if (!std.mem.eql(u8, kind, "message")) return error.UnsupportedSession;
            if (row.object.get("piZigEntryKind")) |v| {
                const projection = if (v == .string) std.meta.stringToEnum(@import("session.zig").EntryKind, v.string) orelse return error.InvalidSession else return error.InvalidSession;
                if (projection != .message) {
                    self.projectionEntries += 1;
                    return;
                }
            }
            return self.message(row);
        }
        if (std.mem.eql(u8, kind, "message")) return self.message(row.object.get("message") orelse return error.InvalidSession);
        if (std.mem.eql(u8, kind, "usage")) return self.add(.usage, row);
        if (!hasUsage(row)) return;
        if (std.mem.eql(u8, kind, "compaction")) return self.add(.compaction, row);
        if (std.mem.eql(u8, kind, "branch_summary")) return self.add(.branch_summary, row);
        // Extensions are not authoritative accounting rows.
    }

    fn hasUsage(row: Value) bool {
        return (row.object.get("usage") orelse Value.null) != .null;
    }

    fn message(self: *File, row: Value) !void {
        if (row != .object) return error.InvalidSession;
        const role = row.object.get("role") orelse return error.InvalidSession;
        if (role != .string) return error.InvalidSession;
        if (std.mem.eql(u8, role.string, "assistant")) return self.add(.assistant, row);
        if (std.mem.eql(u8, role.string, if (self.format == .native) "tool" else "toolResult") and hasUsage(row)) return self.add(.toolResult, row);
    }

    fn add(self: *File, comptime source: Source, row: Value) !void {
        @field(self.byKind, @tagName(source)) += 1;
        const known = row.object.get("piZigUsageKnown") orelse Value{ .bool = true };
        const priced = row.object.get("piZigCostKnown") orelse Value{ .bool = true };
        if (known != .bool or priced != .bool) return error.InvalidSession;
        var u = if (known.bool) Usage.parse(row.object.get("usage"), .pi) else null;
        if (!priced.bool) if (u) |*v| {
            v.cost = null;
        };
        self.totals.add(u);
    }
};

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
