const std = @import("std");
const words = @import("../tui/model_words.zig");

pub const max_aliases = 64;
pub const max_catalog_rows = 1024;
pub const max_admitted_rows = 64;
pub const max_registry_bytes = 20 * 1024;
pub const max_view_bytes = 256 * 1024;

const max_owner_label = 64;
const max_alias_id = 64;
const max_model_id = 256;
const virtual_api = "pi-virtual";

pub const Owner = struct {
    provider: []const u8,
    api: []const u8,
    generation: u64,

    fn eql(self: Owner, other: Owner) bool {
        return self.generation == other.generation and eq(self.provider, other.provider) and eq(self.api, other.api);
    }
};

pub const CatalogRow = struct {
    id: []const u8,
    api: ?[]const u8 = null,
    kind: enum { physical, virtual } = .physical,
};

pub const PhysicalView = struct {
    owner: Owner,
    namespace: []const CatalogRow,
    admitted_ids: []const []const u8,
};

pub const Registration = struct {
    alias_id: []const u8,
    target_model_id: []const u8,
};

pub const PhysicalIdentity = struct {
    provider: []const u8,
    api: []const u8,
    model_id: []const u8,
};

pub const Registry = struct {
    allocator: std.mem.Allocator,
    owner: Owner,
    entries: []const Registration,
    bytes: []u8,

    pub fn init(a: std.mem.Allocator, view: PhysicalView, requested: []const Registration) !Registry {
        if (requested.len > max_aliases) return error.TooManyModelAliases;
        try validateView(view);

        var total = requested.len * @sizeOf(Registration);
        try addBytes(&total, view.owner.provider.len + view.owner.api.len, max_registry_bytes);
        for (requested, 0..) |entry, i| {
            try validateAliasId(entry.alias_id);
            if (!validModelId(entry.target_model_id)) return error.InvalidAliasTarget;
            try addBytes(&total, entry.alias_id.len + entry.target_model_id.len, max_registry_bytes);
            for (requested[0..i]) |earlier| {
                if (eq(earlier.alias_id, entry.alias_id)) return error.DuplicateModelAlias;
            }
        }
        try validateBindings(view, requested);

        const entries = try a.alloc(Registration, requested.len);
        errdefer a.free(entries);
        const bytes = try a.alloc(u8, total - requested.len * @sizeOf(Registration));
        var offset: usize = 0;
        const provider = copyInto(bytes, &offset, view.owner.provider);
        const api = copyInto(bytes, &offset, view.owner.api);
        for (entries, requested) |*out, item| {
            out.* = .{
                .alias_id = copyInto(bytes, &offset, item.alias_id),
                .target_model_id = copyInto(bytes, &offset, item.target_model_id),
            };
        }
        return .{
            .allocator = a,
            .owner = .{ .provider = provider, .api = api, .generation = view.owner.generation },
            .entries = entries,
            .bytes = bytes,
        };
    }

    pub fn deinit(self: *Registry) void {
        self.allocator.free(self.entries);
        self.allocator.free(self.bytes);
        self.* = undefined;
    }

    pub fn lookup(self: *const Registry, current: PhysicalView, alias_id: []const u8) !?PhysicalIdentity {
        try validateAliasId(alias_id);
        if (!self.owner.eql(current.owner)) return error.StaleModelAliasRegistry;
        try validateView(current);
        try validateBindings(current, self.entries);
        for (self.entries) |entry| {
            if (eq(entry.alias_id, alias_id)) return .{
                .provider = self.owner.provider,
                .api = self.owner.api,
                .model_id = entry.target_model_id,
            };
        }
        return null;
    }
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn copyInto(dst: []u8, offset: *usize, source: []const u8) []const u8 {
    const out = dst[offset.*..][0..source.len];
    @memcpy(out, source);
    offset.* += source.len;
    return out;
}

fn addBytes(total: *usize, added: usize, limit: usize) !void {
    if (total.* > limit or added > limit - total.*) return error.ModelAliasByteLimit;
    total.* += added;
}

fn validLabel(value: []const u8, limit: usize) bool {
    if (value.len == 0 or value.len > limit or !std.unicode.utf8ValidateSlice(value)) return false;
    for (value) |c| if (c <= 0x20 or c == 0x7f) return false;
    return true;
}

fn validModelId(id: []const u8) bool {
    return validLabel(id, max_model_id) and std.mem.indexOfAny(u8, id, ",*?\\") == null;
}

fn asciiAlnum(c: u8) bool {
    return (c >= 'a' and c <= 'z') or std.ascii.isDigit(c);
}

fn validateAliasId(id: []const u8) !void {
    if (id.len == 0 or id.len > max_alias_id or !asciiAlnum(id[0])) return error.InvalidModelAlias;
    for (id[1..]) |c| {
        if (!asciiAlnum(c) and c != '-' and c != '_') return error.InvalidModelAlias;
    }
}

fn lessId(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn validateView(view: PhysicalView) !void {
    const owner = view.owner;
    if (owner.generation == 0 or !validLabel(owner.provider, max_owner_label) or
        !validLabel(owner.api, max_owner_label) or eq(owner.api, virtual_api)) return error.InvalidModelAliasOwner;
    if (view.namespace.len > max_catalog_rows or view.admitted_ids.len > max_admitted_rows) return error.ModelAliasViewTooLarge;

    var total = view.namespace.len * @sizeOf(CatalogRow) + view.admitted_ids.len * @sizeOf([]const u8);
    try addBytes(&total, owner.provider.len + owner.api.len, max_view_bytes);
    var ids: [max_catalog_rows][]const u8 = undefined;
    for (view.namespace, 0..) |row, i| {
        if (!validModelId(row.id)) return error.InvalidAliasCatalog;
        try addBytes(&total, row.id.len, max_view_bytes);
        if (row.api) |api| {
            if (!validLabel(api, max_owner_label)) return error.InvalidAliasCatalog;
            if (row.kind == .physical and eq(api, virtual_api)) return error.InvalidAliasCatalog;
            try addBytes(&total, api.len, max_view_bytes);
        }
        ids[i] = row.id;
    }
    const sorted = ids[0..view.namespace.len];
    std.mem.sortUnstable([]const u8, sorted, {}, lessId);
    if (sorted.len > 1) {
        for (sorted[0 .. sorted.len - 1], sorted[1..]) |a, b| {
            if (eq(a, b)) return error.DuplicateAliasCatalogId;
        }
    }
    for (view.admitted_ids, 0..) |id, i| {
        if (!validModelId(id)) return error.InvalidAliasAdmission;
        try addBytes(&total, id.len, max_view_bytes);
        for (view.admitted_ids[0..i]) |other| if (eq(other, id)) return error.DuplicateAliasAdmission;
        try requirePhysical(view, id);
    }
}

fn requirePhysical(view: PhysicalView, id: []const u8) !void {
    for (view.namespace) |row| {
        if (!eq(row.id, id)) continue;
        if (row.kind != .physical) return error.VirtualAliasTarget;
        const api = row.api orelse return error.UnboundAliasTarget;
        if (!eq(api, view.owner.api)) return error.AliasTargetApiMismatch;
        return;
    }
    return error.UnknownAliasTarget;
}

fn shadows(catalog_id: []const u8, alias_id: []const u8) !bool {
    if (std.ascii.eqlIgnoreCase(catalog_id, alias_id)) return true;
    for (catalog_id) |c| {
        if (c >= 0x80) break;
    } else return false;
    var storage: [max_model_id]u21 = undefined;
    const lower = try words.lower(&storage, catalog_id);
    if (lower.len != alias_id.len) return false;
    for (lower, alias_id) |cp, c| if (cp != @as(u21, c)) return false;
    return true;
}

fn validateBindings(view: PhysicalView, entries: []const Registration) !void {
    for (entries) |entry| {
        for (view.namespace) |row| {
            if (try shadows(row.id, entry.alias_id)) return error.ModelAliasShadowsCatalog;
        }
        for (entries) |candidate| {
            if (try shadows(entry.target_model_id, candidate.alias_id)) return error.AliasTargetIsAlias;
        }
        try requirePhysical(view, entry.target_model_id);
        for (view.admitted_ids) |id| {
            if (eq(id, entry.target_model_id)) break;
        } else return error.AliasTargetNotAdmitted;
    }
}

const fixture_api = "fixture-text";
const fixture_literal = "other-lab/model:high";
const fixture_owner: Owner = .{ .provider = "fixture-lab", .api = fixture_api, .generation = 1 };
const fixture_catalog = [_]CatalogRow{
    .{ .id = fixture_literal, .api = fixture_api },
    .{ .id = "physical-two", .api = fixture_api },
    .{ .id = "different-wire", .api = "other-wire" },
    .{ .id = "unbound" },
    .{ .id = "virtual-fixture", .api = virtual_api, .kind = .virtual },
    .{ .id = "\u{212a}elvin", .api = fixture_api },
};
const fixture_view: PhysicalView = .{
    .owner = fixture_owner,
    .namespace = &fixture_catalog,
    .admitted_ids = &.{ fixture_literal, "physical-two" },
};

test "explicit model alias owns labels and returns only the unchanged physical triple" {
    const t = std.testing;
    var alias = [_]u8{ 'f', 'a', 's', 't' };
    var model: [fixture_literal.len]u8 = undefined;
    @memcpy(&model, fixture_literal);
    var provider: [fixture_owner.provider.len]u8 = undefined;
    @memcpy(&provider, fixture_owner.provider);
    var owner_view = fixture_view;
    owner_view.owner.provider = &provider;
    var table = try Registry.init(t.allocator, owner_view, &.{.{ .alias_id = &alias, .target_model_id = &model }});
    defer table.deinit();
    @memset(&alias, 'x');
    @memset(&model, 'x');
    @memset(&provider, 'x');

    const identity = (try table.lookup(fixture_view, "fast")).?;
    try t.expectEqualStrings(fixture_owner.provider, identity.provider);
    try t.expectEqualStrings(fixture_api, identity.api);
    try t.expectEqualStrings(fixture_literal, identity.model_id);
    try t.expect((try table.lookup(fixture_view, "fas")) == null);
    try t.expect((try table.lookup(fixture_view, "physical-two")) == null);
    try t.expectError(error.InvalidModelAlias, table.lookup(fixture_view, "Fast"));
    try t.expectError(error.InvalidModelAlias, table.lookup(fixture_view, "fast:high"));
    try t.expectError(error.InvalidModelAlias, table.lookup(fixture_view, "fixture-lab/fast"));
}

test "model aliases cannot shadow physical descriptors or other reserved identities" {
    const t = std.testing;
    for ([_][]const u8{ "physical-two", "virtual-fixture", "different-wire", "unbound", "kelvin" }) |alias| {
        try t.expectError(error.ModelAliasShadowsCatalog, Registry.init(t.allocator, fixture_view, &.{.{
            .alias_id = alias,
            .target_model_id = fixture_literal,
        }}));
    }
    try t.expectError(error.DuplicateModelAlias, Registry.init(t.allocator, fixture_view, &.{
        .{ .alias_id = "fast", .target_model_id = fixture_literal },
        .{ .alias_id = "fast", .target_model_id = "physical-two" },
    }));
}

test "model alias bindings refuse self edges and cycles without following any edge" {
    const t = std.testing;
    try t.expectError(error.AliasTargetIsAlias, Registry.init(t.allocator, fixture_view, &.{
        .{ .alias_id = "one", .target_model_id = "one" },
    }));
    try t.expectError(error.AliasTargetIsAlias, Registry.init(t.allocator, fixture_view, &.{
        .{ .alias_id = "one", .target_model_id = "TWO" },
        .{ .alias_id = "two", .target_model_id = "one" },
    }));
    try t.expectError(error.UnknownAliasTarget, Registry.init(t.allocator, fixture_view, &.{
        .{ .alias_id = "fast", .target_model_id = "other-lab/model" },
    }));
}

test "model alias target must be physical on the exact owner API and already admitted" {
    const t = std.testing;
    try t.expectError(error.VirtualAliasTarget, Registry.init(t.allocator, fixture_view, &.{
        .{ .alias_id = "fast", .target_model_id = "virtual-fixture" },
    }));
    try t.expectError(error.AliasTargetApiMismatch, Registry.init(t.allocator, fixture_view, &.{
        .{ .alias_id = "fast", .target_model_id = "different-wire" },
    }));
    try t.expectError(error.UnboundAliasTarget, Registry.init(t.allocator, fixture_view, &.{
        .{ .alias_id = "fast", .target_model_id = "unbound" },
    }));
    try t.expectError(error.AliasTargetNotAdmitted, Registry.init(t.allocator, fixture_view, &.{
        .{ .alias_id = "fast", .target_model_id = "\u{212a}elvin" },
    }));
}

test "model alias lookup fails closed for stale owner and any invalid current binding" {
    const t = std.testing;
    var table = try Registry.init(t.allocator, fixture_view, &.{
        .{ .alias_id = "fast", .target_model_id = fixture_literal },
        .{ .alias_id = "slow", .target_model_id = "physical-two" },
    });
    defer table.deinit();
    var current = fixture_view;
    current.owner.provider = "different-lab";
    try t.expectError(error.StaleModelAliasRegistry, table.lookup(current, "fast"));
    current = fixture_view;
    current.owner.api = "different-api";
    try t.expectError(error.StaleModelAliasRegistry, table.lookup(current, "fast"));
    current = fixture_view;
    current.owner.generation += 1;
    try t.expectError(error.StaleModelAliasRegistry, table.lookup(current, "fast"));
    current = fixture_view;
    current.admitted_ids = &.{fixture_literal};
    try t.expectError(error.AliasTargetNotAdmitted, table.lookup(current, "fast"));
    current = fixture_view;
    const shadowed = fixture_catalog ++ [_]CatalogRow{.{ .id = "SLOW", .api = fixture_api }};
    current.namespace = &shadowed;
    try t.expectError(error.ModelAliasShadowsCatalog, table.lookup(current, "fast"));
    current = fixture_view;
    current.admitted_ids = &.{ fixture_literal, fixture_literal };
    try t.expectError(error.DuplicateAliasAdmission, table.lookup(current, "fast"));
    current = fixture_view;
    const duplicate = fixture_catalog ++ [_]CatalogRow{.{ .id = "physical-two", .api = "different-api" }};
    current.namespace = &duplicate;
    try t.expectError(error.DuplicateAliasCatalogId, table.lookup(current, "fast"));
}

test "model alias count and aggregate input budgets are independently bounded" {
    const t = std.testing;
    const many = [_]Registration{.{ .alias_id = "x", .target_model_id = fixture_literal }} ** (max_aliases + 1);
    try t.expectError(error.TooManyModelAliases, Registry.init(t.allocator, fixture_view, &many));

    const LongNames = struct {
        const target = "m" ** max_model_id;
        const catalog = [_]CatalogRow{.{ .id = target, .api = fixture_api }};
        fn aliases() [max_aliases][max_alias_id]u8 {
            var names = [_][max_alias_id]u8{[_]u8{'a'} ** max_alias_id} ** max_aliases;
            for (&names, 0..) |*name, i| {
                name[0] = 'a' + @as(u8, @intCast(i / 26));
                name[1] = 'a' + @as(u8, @intCast(i % 26));
            }
            return names;
        }
    };
    const names = LongNames.aliases();
    var registrations: [max_aliases]Registration = undefined;
    for (&registrations, &names) |*registration, *name| {
        registration.* = .{ .alias_id = name, .target_model_id = LongNames.target };
    }
    var view = fixture_view;
    view.namespace = &LongNames.catalog;
    view.admitted_ids = &.{LongNames.target};
    try t.expectError(error.ModelAliasByteLimit, Registry.init(t.allocator, view, &registrations));

    const oversized_view = [_]CatalogRow{.{ .id = LongNames.target, .api = fixture_api }} ** max_catalog_rows;
    view.namespace = &oversized_view;
    try t.expectError(error.ModelAliasByteLimit, Registry.init(t.allocator, view, &.{}));
}
