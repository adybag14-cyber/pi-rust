//! Explain references against inert descriptors. No environment, client,
//! network, settings, token or tool access. This diagnostic never switches
//! a running session and never invents a model when lookup fails.
const std = @import("std");
const Allocator = std.mem.Allocator;
const words = @import("../tui/model_words.zig");
const search = @import("../tui/model_search.zig");
const trim = @import("../agent/command_space.zig").trim;
const thinkingLevel = @import("resources.zig").thinkingLevel;

pub const Request = struct {
    text: []const u8,
    provider: ?[]const u8 = null,
    thinking_suffix: enum { none, strict, lenient } = .strict,
    fuzzy: bool = true,
    /// Explicit provider names used only to break ties. This is neither
    /// credential lookup nor authorization. Empty means no preference.
    preferred_providers: []const []const u8 = &.{},
};

pub const Target = struct {
    provider: []const u8,
    provider_models: []const usize,
    model_text: []const u8,
    model_id: []const u8,
    thinking_level: ?[]const u8 = null,
};

pub const Resolution = struct {
    memory: std.heap.ArenaAllocator,
    status: enum { resolved, ambiguous, not_found } = .not_found,
    /// All indices refer to the original caller-supplied catalog.
    model: ?usize = null,
    candidates: []const usize = &.{},
    usable_count: usize = 0,
    thinking_level: ?[]const u8 = null,
    warning: ?[]const u8 = null,
    /// A miss can still identify a provider. Never treat that as a hit.
    target: ?Target = null,

    pub fn deinit(self: *Resolution) void {
        self.memory.deinit();
        self.* = undefined;
    }
};

const limit = 384;
const max_suffixes = 16;

fn eq(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn lower(a: Allocator, raw: []const u8) ![]const u8 {
    var folded: [limit]u21 = undefined;
    var output: [limit * 4]u8 = undefined;
    var n: usize = 0;
    for (try words.lower(&folded, raw)) |cp| {
        n += try std.unicode.utf8Encode(cp, output[n..]);
    }
    return a.dupe(u8, output[0..n]);
}

fn dated(id: []const u8) bool {
    if (id.len < 9 or id[id.len - 9] != '-') return false;
    for (id[id.len - 8 ..]) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

const Row = struct {
    index: usize,
    provider: []const u8,
    id: []const u8,
    name: []const u8,
    rank: u16,
    preferred: bool,

    fn contains(self: Row, query: []const u8) bool {
        return std.mem.indexOf(u8, self.id, query) != null or std.mem.indexOf(u8, self.name, query) != null;
    }

    fn better(self: Row, other: ?Row) bool {
        const previous = other orelse return true;
        if (self.rank != previous.rank) return self.rank < previous.rank;
        if (dated(self.id) != dated(previous.id)) return !dated(self.id);
        return std.mem.order(u8, self.id, previous.id) == .gt;
    }
};

const Prefix = struct {
    provider: []const u8,
    rest: []const u8,
};

const Context = struct {
    work: Allocator,
    pool: []const Row,
    fuzzy: bool,

    fn init(a: Allocator, items: []const search.Item, request: Request) !Context {
        if (items.len > search.max_items or request.preferred_providers.len > search.max_items)
            return error.TooManySearchItems;
        const preferred = try a.alloc([]const u8, request.preferred_providers.len);
        for (preferred, request.preferred_providers) |*key, name| {
            if (name.len == 0 or name.len > 64) return error.InvalidReferenceProvider;
            key.* = try lower(a, name);
        }
        const constraint = if (request.provider) |name| blk: {
            if (name.len == 0 or name.len > 64) return error.InvalidReferenceProvider;
            break :blk try lower(a, name);
        } else null;
        const rows = try a.alloc(Row, items.len);
        var count: usize = 0;
        var known: std.StringHashMapUnmanaged(void) = .empty;
        for (items, 0..) |item, i| {
            try item.validate();
            const provider = try lower(a, item.provider);
            if (constraint) |only| if (!eq(provider, only)) continue;
            const id = try lower(a, item.id);
            const key = try std.fmt.allocPrint(a, "{d}:{s}{s}", .{ provider.len, provider, id });
            if ((try known.getOrPut(a, key)).found_existing) return error.DuplicateReferenceModel;
            const has_preference = for (preferred) |name| {
                if (eq(provider, name)) break true;
            } else false;
            rows[count] = .{
                .index = i,
                .provider = provider,
                .id = id,
                .name = try lower(a, item.name),
                .rank = item.rank,
                .preferred = has_preference,
            };
            count += 1;
        }
        return .{ .work = a, .pool = rows[0..count], .fuzzy = request.fuzzy };
    }

    // A provider name may itself contain '/'. Test only slash boundaries
    // in the original bytes, longest first: lowercasing can change length.
    fn split(self: Context, raw: []const u8) !?Prefix {
        var end = raw.len;
        while (std.mem.lastIndexOfScalar(u8, raw[0..end], '/')) |slash| {
            end = slash;
            const rest = trim(raw[slash + 1 ..]);
            const part = trim(raw[0..slash]);
            if (part.len == 0 or rest.len == 0 or part.len > 64) continue;
            const prefix = try lower(self.work, part);
            for (self.pool) |row| {
                if (eq(prefix, row.provider)) return .{ .provider = row.provider, .rest = rest };
            }
        }
        return null;
    }

    fn namedMatch(self: Context, prefix: Prefix, whole: []const u8) !?Row {
        const hint = try lower(self.work, prefix.rest);
        var literal: ?Row = null;
        var candidate: ?Row = null;
        for (self.pool) |row| {
            if (!eq(row.provider, prefix.provider)) continue;
            if (eq(row.id, hint)) return row;
            if (eq(row.id, whole)) literal = row;
            if (self.fuzzy and hint[0] != ':' and row.contains(hint) and row.better(candidate)) candidate = row;
        }
        return literal orelse candidate;
    }

    /// A slash may be a provider hint or part of a gateway's literal ID.
    /// Resolve the full candidate set before considering weaker matches.
    fn qualified(self: Context, raw: []const u8, key: []const u8, result: *Resolution) !bool {
        const named = if (try self.split(raw)) |prefix| try self.namedMatch(prefix, key) else null;
        var ids: [search.max_items]usize = undefined;
        var count: usize = 0;
        var preferred: usize = 0;
        var first_preferred: ?usize = null;
        if (named) |row| {
            if (row.preferred) {
                result.model = row.index;
                return true;
            }
            ids[0] = row.index;
            count = 1;
        }
        for (self.pool) |row| {
            if (!eq(row.id, key)) continue;
            if (named) |selected| if (selected.index == row.index) continue;
            ids[count] = row.index;
            count += 1;
            if (row.preferred) {
                first_preferred = row.index;
                preferred += 1;
            }
        }
        if (count == 0) return false;
        if (count == 1 or (named != null and preferred == 0)) {
            result.model = ids[0];
        } else if (preferred == 1) {
            result.model = first_preferred.?;
        } else {
            result.candidates = try result.memory.allocator().dupe(usize, ids[0..count]);
            result.usable_count = preferred;
        }
        return true;
    }

    fn partial(self: Context, key: []const u8, result: *Resolution) !bool {
        var best: ?Row = null;
        var preferred: ?Row = null;
        for (self.pool) |row| {
            if (!row.contains(key)) continue;
            if (row.better(best)) best = row;
            if (row.preferred and row.better(preferred)) preferred = row;
        }
        const chosen = preferred orelse (best orelse return false);
        var ids: [search.max_items]usize = undefined;
        var count: usize = 0;
        for (self.pool) |row| {
            if (preferred != null and !row.preferred) continue;
            if (!eq(row.id, chosen.id) or !row.contains(key)) continue;
            ids[count] = row.index;
            count += 1;
        }
        if (count == 1) {
            result.model = chosen.index;
        } else {
            result.candidates = try result.memory.allocator().dupe(usize, ids[0..count]);
            result.usable_count = if (preferred != null) count else 0;
        }
        return true;
    }

    fn target(self: Context, items: []const search.Item, text: []const u8, request: Request, a: Allocator) !?Target {
        if (self.pool.len == 0) return null;
        const prefix = try self.split(text);
        const provider = if (request.provider != null) self.pool[0].provider else if (prefix) |hint| hint.provider else return null;
        const model_text = if (prefix) |hint| hint.rest else text;
        const indices = try a.alloc(usize, self.pool.len);
        var n: usize = 0;
        for (self.pool) |row| {
            if (!eq(row.provider, provider)) continue;
            indices[n] = row.index;
            n += 1;
        }
        var miss = Target{
            .provider = try a.dupe(u8, items[indices[0]].provider),
            .provider_models = indices[0..n],
            .model_text = model_text,
            .model_id = model_text,
        };
        if (request.thinking_suffix != .none) {
            if (std.mem.lastIndexOfScalar(u8, model_text, ':')) |i| {
                if (thinkingLevel(model_text[i + 1 ..])) |level| {
                    miss.model_id = model_text[0..i];
                    miss.thinking_level = level;
                } else |_| {}
            }
        }
        return miss;
    }
};

/// The returned snapshot owns all text, but identifies caller models by
/// original index. A diagnostic is not proof of availability or permission.
pub fn resolve(gpa: Allocator, items: []const search.Item, request: Request) !Resolution {
    if (request.text.len > limit) return error.ModelReferenceTooLong;
    var result = Resolution{ .memory = .init(gpa) };
    errdefer result.deinit();
    const a = result.memory.allocator();
    var work = std.heap.ArenaAllocator.init(gpa);
    defer work.deinit();
    const ctx = try Context.init(work.allocator(), items, request);
    const original = try a.dupe(u8, trim(request.text));
    if (original.len == 0) return result;

    // Resolve the literal text first at every level. Iterate rather than
    // recursively consuming an arbitrary number of colon-delimited groups.
    var text: []const u8 = original;
    var depth: usize = 0;
    var level: ?[]const u8 = null;
    var warning: ?[]const u8 = null;
    while (text.len != 0) {
        const key = try lower(ctx.work, text);
        // A suffix by itself must not fuzzy-match another model's tag.
        // An explicit literal ID is still allowed by qualified().
        if (try ctx.qualified(text, key, &result) or (ctx.fuzzy and key[0] != ':' and try ctx.partial(key, &result))) {
            result.status = if (result.model != null) .resolved else .ambiguous;
            result.warning = warning;
            result.thinking_level = if (warning == null) level else null;
            return result;
        }
        if (request.thinking_suffix == .none) break;
        const i = std.mem.lastIndexOfScalar(u8, text, ':') orelse break;
        if (depth == max_suffixes) return error.TooManyModelSuffixes;
        const suffix = text[i + 1 ..];
        if (thinkingLevel(suffix)) |parsed| {
            if (level == null) level = parsed;
        } else |_| {
            if (request.thinking_suffix == .strict) break;
            if (warning == null) warning = try std.fmt.allocPrint(a, "Invalid thinking level \"{s}\" in pattern \"{s}\". Using default instead.", .{ suffix, text });
        }
        depth += 1;
        text = text[0..i];
    }
    result.target = try ctx.target(items, original, request, a);
    return result;
}

fn qualifiedId(a: Allocator, item: search.Item) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}/{s}", .{ item.provider, item.id });
}

test "all 38 pinned Pi references agree in both catalog orders" {
    const t = std.testing;
    const Fixture = struct {
        catalog: []search.Item,
        cases: []const struct {
            request: Request,
            expected: struct {
                model: ?[]const u8 = null,
                thinkingLevel: ?[]const u8 = null,
                warning: ?[]const u8 = null,
                ambiguous: ?[]const []const u8 = null,
                usableCount: ?usize = null,
                not_found: bool = false,
            },
        },
    };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fixture = try std.json.parseFromSliceLeaky(Fixture, a, @embedFile("model_reference_cases.json"), .{});
    try t.expectEqual(22, fixture.catalog.len);
    try t.expectEqual(38, fixture.cases.len);
    for (0..2) |order| {
        if (order == 1) std.mem.reverse(search.Item, fixture.catalog);
        for (fixture.cases, 0..) |probe, index| {
            errdefer std.debug.print("Model reference {d}, order {d}, text {s}\n", .{ index, order, probe.request.text });
            var r = try resolve(t.allocator, fixture.catalog, probe.request);
            defer r.deinit();
            const want = probe.expected;
            if (want.not_found) {
                try t.expect(r.status == .not_found and r.model == null and r.candidates.len == 0);
            } else if (want.ambiguous) |ids| {
                try t.expect(r.status == .ambiguous and r.model == null and r.target == null);
                try t.expectEqual(ids.len, r.candidates.len);
                try t.expectEqual(want.usableCount.?, r.usable_count);
                for (ids) |id| {
                    for (r.candidates) |i| {
                        if (eq(id, try qualifiedId(a, fixture.catalog[i]))) break;
                    } else return error.MissingCandidate;
                }
            } else {
                try t.expect(r.status == .resolved and r.target == null and r.candidates.len == 0);
                try t.expectEqualStrings(want.model.?, try qualifiedId(a, fixture.catalog[r.model.?]));
                if (want.thinkingLevel) |expected| {
                    try t.expectEqualStrings(expected, r.thinking_level.?);
                } else try t.expect(r.thinking_level == null);
                if (want.warning) |fragment| {
                    try t.expect(std.mem.indexOf(u8, r.warning.?, fragment) != null);
                } else try t.expect(r.warning == null);
            }
        }
    }
}

test "resolution target survives caller edits and does not authorize a fallback" {
    const t = std.testing;
    var query = "vendor/test/missing:high".*;
    var provider = "vendor/test".*;
    const items = [_]search.Item{
        .{ .provider = "vendor", .id = "first" },
        .{ .provider = &provider, .id = "other" },
        .{ .provider = &provider, .id = "second" },
    };
    var r = try resolve(t.allocator, &items, .{ .text = &query });
    defer r.deinit();
    @memset(&query, 'x');
    @memset(&provider, 'y');
    try t.expect(r.status == .not_found and r.model == null);
    const miss = r.target.?;
    try t.expectEqualStrings("vendor/test", miss.provider);
    try t.expectEqualStrings("missing:high", miss.model_text);
    try t.expectEqualStrings("missing", miss.model_id);
    try t.expectEqualStrings("high", miss.thinking_level.?);
    try t.expectEqualSlices(usize, &.{ 1, 2 }, miss.provider_models);
}

test "whole IDs win over valid suffixes and bracket characters are literal" {
    const t = std.testing;
    const items = [_]search.Item{
        .{ .provider = "lab", .id = "foo" },
        .{ .provider = "lab", .id = "foo:high" },
        .{ .provider = "lab", .id = "foo[1m]" },
    };
    var exact = try resolve(t.allocator, &items, .{ .text = "foo:high" });
    defer exact.deinit();
    try t.expect(exact.model.? == 1 and exact.thinking_level == null);
    var annotated = try resolve(t.allocator, &items, .{ .text = "foo[1m]:low" });
    defer annotated.deinit();
    try t.expect(annotated.model.? == 2 and eq("low", annotated.thinking_level.?));
    var empty = try resolve(t.allocator, &items, .{ .text = ":high" });
    defer empty.deinit();
    try t.expect(empty.status == .not_found and empty.target == null);
    try t.expectError(error.DuplicateReferenceModel, resolve(t.allocator, &.{ items[1], items[1] }, .{ .text = "foo" }));
    try t.expectError(error.ModelReferenceTooLong, resolve(t.allocator, &items, .{ .text = "x" ** 385 }));
    try t.expectError(error.TooManyModelSuffixes, resolve(t.allocator, &items, .{ .text = "z" ++ ":low" ** 17 }));
}

fn allocationScenario(a: Allocator) !void {
    const items = [_]search.Item{ .{ .provider = "a", .id = "model" }, .{ .provider = "b", .id = "model" } };
    var multiple = try resolve(a, &items, .{ .text = "model:invalid", .thinking_suffix = .lenient });
    defer multiple.deinit();
    try std.testing.expect(multiple.warning != null and multiple.candidates.len == 2);
    var miss = try resolve(a, &items, .{ .text = "a/other:max" });
    defer miss.deinit();
    try std.testing.expect(miss.target != null and miss.model == null);
}

test "resolution failure releases working data and partial snapshots" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationScenario, .{});
}

test "Unicode reference boundaries and lowercase duplicate diagnostics" {
    const t = std.testing;
    // The lowercased provider expands to i + COMBINING DOT ABOVE.
    // Find the split in the caller's bytes, not a folded string's offsets.
    const items = [_]search.Item{
        .{ .provider = "İ", .id = "model" },
        .{ .provider = "İ/εργαστήριο", .id = "ΔΟΣ" },
        .{ .provider = "lab", .id = "foo" },
    };
    var resolved = try resolve(t.allocator, &items, .{ .text = "\u{a0}İ/ΕΡΓΑΣΤΉΡΙΟ / δος:high\u{3000}" });
    defer resolved.deinit();
    try t.expect(resolved.status == .resolved and resolved.model.? == 1 and eq(resolved.thinking_level.?, "high"));
    const duplicate = search.Item{ .provider = "i\u{307}", .id = "MODEL" };
    try t.expectError(error.DuplicateReferenceModel, resolve(t.allocator, &.{ items[0], duplicate }, .{ .text = "model" }));
    try t.expectError(error.InvalidUtf8, resolve(t.allocator, &items, .{ .text = "bad\xff" }));
    try t.expectError(error.InvalidReferenceProvider, resolve(t.allocator, &items, .{ .text = "foo", .provider = "" }));
    try t.expectError(error.TooManySearchItems, resolve(t.allocator, &([_]search.Item{items[0]} ** (search.max_items + 1)), .{ .text = "model" }));
}

test "limits apply after literal tags, and invalid suffixes cannot hide real matches" {
    const t = std.testing;
    const literal = "name" ++ ":low" ** 18;
    const items = [_]search.Item{ .{ .provider = "lab", .id = "name" }, .{ .provider = "lab", .id = literal } };
    var direct = try resolve(t.allocator, &items, .{ .text = literal });
    defer direct.deinit();
    try t.expect(direct.model.? == 1 and direct.warning == null and direct.thinking_level == null);
    var nested = try resolve(t.allocator, &items, .{ .text = "name" ++ ":max" ** 15 ++ ":minimal" });
    defer nested.deinit();
    try t.expect(nested.model.? == 0 and eq(nested.thinking_level.?, "minimal"));
    var warning = try resolve(t.allocator, &items, .{ .text = "name:bogus:max", .thinking_suffix = .lenient });
    defer warning.deinit();
    try t.expect(warning.model.? == 0 and warning.thinking_level == null);
    try t.expectEqualStrings("Invalid thinking level \"bogus\" in pattern \"name:bogus\". Using default instead.", warning.warning.?);
    var strict = try resolve(t.allocator, &items, .{ .text = "name:bogus:max", .thinking_suffix = .strict });
    defer strict.deinit();
    try t.expect(strict.model == null and strict.warning == null and strict.status == .not_found);
}
