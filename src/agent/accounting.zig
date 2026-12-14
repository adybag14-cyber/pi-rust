//! Secret-free whole-file usage accounting. No paths, labels, messages,
//! model arguments, extension data or user-supplied strings in the default
//! output. Model grouping is opt-in: identifiers can themselves be private.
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

pub const Builder = struct {
    memory: std.heap.ArenaAllocator,
    indices: std.StringHashMapUnmanaged(usize) = .empty,
    groups: std.ArrayList(Group) = .empty,

    pub fn init(a: std.mem.Allocator) Builder {
        return .{ .memory = std.heap.ArenaAllocator.init(a) };
    }

    pub fn add(self: *Builder, source: Source, u: ?Usage, vendor: ?[]const u8, flavor: ?[]const u8, id: ?[]const u8) !void {
        const provider = label(vendor);
        const api = label(flavor);
        const model = label(id);
        // validLabel disallows NUL and caps each component at 256 bytes.
        // Do not combine e.g. "x/y", "z" with "x", "y/z".
        var buf: [3 * 256 + 2]u8 = undefined;
        const key = try std.fmt.bufPrint(&buf, "{s}\x00{s}\x00{s}", .{ provider, api, model });
        const i = self.indices.get(key) orelse blk: {
            const n = self.groups.items.len;
            if (n >= 256) return error.TooManyUsageModels;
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
    }

    /// Move the allocation owner; do not reuse this builder afterwards.
    pub fn finish(self: *Builder) Models {
        for (self.groups.items) |*group| group.totals.finish();
        const result: Models = .{ .memory = self.memory, .groups = self.groups.items };
        self.* = undefined;
        return result;
    }
};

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
            return self.message(groups, row);
        }
        if (std.mem.eql(u8, kind, "message")) return self.message(groups, row.object.get("message") orelse return error.InvalidSession);
        if (std.mem.eql(u8, kind, "usage")) return self.add(groups, .usage, row);
        if (!hasUsage(row)) return;
        if (std.mem.eql(u8, kind, "compaction")) return self.add(groups, .compaction, row);
        if (std.mem.eql(u8, kind, "branch_summary")) return self.add(groups, .branch_summary, row);
        // Extensions are not authoritative accounting rows.
    }

    fn hasUsage(row: Value) bool {
        return (row.object.get("usage") orelse Value.null) != .null;
    }

    fn message(self: *File, groups: ?*Builder, row: Value) !void {
        if (row != .object) return error.InvalidSession;
        const role = row.object.get("role") orelse return error.InvalidSession;
        if (role != .string) return error.InvalidSession;
        if (std.mem.eql(u8, role.string, "assistant")) return self.add(groups, .assistant, row);
        if (std.mem.eql(u8, role.string, if (self.format == .native) "tool" else "toolResult") and hasUsage(row)) return self.add(groups, .toolResult, row);
    }

    fn add(self: *File, groups: ?*Builder, comptime source: Source, row: Value) !void {
        @field(self.byKind, @tagName(source)) += 1;
        const known = row.object.get("piZigUsageKnown") orelse Value{ .bool = true };
        const priced = row.object.get("piZigCostKnown") orelse Value{ .bool = true };
        if (known != .bool or priced != .bool) return error.InvalidSession;
        var u = if (known.bool) Usage.parse(row.object.get("usage"), .pi) else null;
        if (!priced.bool) if (u) |*v| {
            v.cost = null;
        };
        self.totals.add(u);
        if (groups) |collector| try collector.add(source, u, fromRow(row, "provider"), fromRow(row, "api"), fromRow(row, "model"));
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
