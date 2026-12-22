//! Opt-in, local-only model discovery. Keep legacy --list-models output
//! stable unless a style is requested. Never print endpoints or headers.
const std = @import("std");
const models = @import("models.zig");
const search = @import("../tui/model_search.zig");
const render = @import("../tui/render.zig");
const Allocator = std.mem.Allocator;

pub fn selectorLabel(a: Allocator, item: search.Item, current: bool) ![]const u8 {
    const name = try search.distinctName(item.id, item.name);
    const prefix: []const u8 = if (current) "* " else "";
    return std.fmt.allocPrint(a, "{s}{s}/{s}{s}{s}{s}{s}{s}", .{
        prefix,                         item.provider,  item.id,
        if (name != null) " (" else "", name orelse "", if (name != null) ")" else "",
        if (item.label.len != 0) " · " else "",
        item.label,
    });
}

// JS toFixed(1) rounds the exact positive binary value, breaking ties
// upward. Rounding an integer token count *before* the division would
// give 1.2K instead of 1.1K at 1,150. Normalized values are in [1,1000].
fn count(a: Allocator, n: ?usize) ![]const u8 {
    const value = n orelse return "?";
    if (value < 1000) return std.fmt.allocPrint(a, "{d}", .{value});
    if (value > 1_000_000_000) return error.InvalidModelLimit;
    const scale: usize = if (value < 1_000_000) 1000 else 1_000_000;
    const suffix: u8 = if (scale == 1000) 'K' else 'M';
    if (value % scale == 0) return std.fmt.allocPrint(a, "{d}{c}", .{ value / scale, suffix });
    const ratio = @as(f64, @floatFromInt(value)) / @as(f64, @floatFromInt(scale));
    const bits: u64 = @bitCast(ratio);
    const unit: u64 = 1 << 52;
    const numerator = (bits & (unit - 1)) | unit;
    const shift: u6 = @intCast(1075 - (bits >> 52));
    const denominator = @as(u64, 1) << shift;
    const tenths = (numerator * 10 + denominator / 2) / denominator;
    return std.fmt.allocPrint(a, "{d}.{d}{c}", .{ tenths / 10, tenths % 10, suffix });
}

const Row = [6][]const u8;
const header: Row = .{ "provider", "model", "context", "max-out", "thinking", "images" };

fn fields(a: Allocator, model: models.Model) !Row {
    return .{
        model.provider,
        model.id,
        try count(a, model.contextWindow),
        try count(a, model.maxTokens),
        if (model.reasoning) |yes| (if (yes) "yes" else "no") else "?",
        if (model.input == null) "?" else if (model.blocksImages()) "no" else "yes",
    };
}

fn measure(text: []const u8) !usize {
    var it = (try std.unicode.Utf8View.init(text)).iterator();
    var n: usize = 0;
    while (it.nextCodepoint()) |cp| n += @as(usize, if (cp > 0xffff) 2 else 1);
    return n;
}

fn exactProviderBefore(choices: []const models.Choice, left: search.Hit, right: search.Hit) bool {
    const x = choices[left.index].model.provider;
    const y = choices[right.index].model.provider;
    // Within one ASCII-folded block, give lowercase spellings the local tie.
    const spelling = std.mem.order(u8, x, y);
    if (spelling != .eq) return spelling == .gt;
    return left.order < right.order;
}

fn groupTableProviders(choices: []const models.Choice, hits: []search.Hit) void {
    // Search has already sorted folded providers, then rank and ID. Keep the
    // exact provider labels contiguous without changing their internal order.
    var start: usize = 0;
    while (start < hits.len) {
        const provider = choices[hits[start].index].model.provider;
        var end = start + 1;
        var mixed = false;
        while (end < hits.len) : (end += 1) {
            const next_provider = choices[hits[end].index].model.provider;
            if (!std.ascii.eqlIgnoreCase(provider, next_provider)) break;
            mixed = mixed or !std.mem.eql(u8, provider, next_provider);
        }
        if (mixed) {
            const block = hits[start..end];
            for (block, 0..) |*hit, order| hit.order = order;
            std.mem.sortUnstable(search.Hit, block, choices, exactProviderBefore);
        }
        start = end;
    }
}

fn table(arena: Allocator, io: std.Io, choices: []const models.Choice, hits: []const search.Hit) !void {
    const rows = try arena.alloc(Row, hits.len + 1);
    rows[0] = header;
    for (hits, rows[1..]) |hit, *row| row.* = try fields(arena, choices[hit.index].model);
    var widths = [_]usize{0} ** header.len;
    for (rows) |row| {
        for (row, &widths) |cell, *w| w.* = @max(w.*, try measure(cell));
    }
    for (rows) |row| {
        var line: [640]u8 = undefined;
        var n: usize = 0;
        for (row, widths, 0..) |cell, w, i| {
            const pad = if (i == row.len - 1) 0 else w - try measure(cell) + 2;
            if (n + cell.len + pad > line.len) return error.ModelTextTooLong;
            @memcpy(line[n..][0..cell.len], cell);
            n += cell.len;
            @memset(line[n..][0..pad], ' ');
            n += pad;
        }
        try render.printLine(io, line[0..n]);
    }
}

/// Uses the startup arena. Table mode lists unknown capabilities as '?'
/// instead of inventing a limit, a price, or a provider entitlement.
pub fn show(arena: Allocator, io: std.Io, choices: []const models.Choice, style: search.Style, query: []const u8, json: bool) !void {
    const items = try arena.alloc(search.Item, choices.len);
    for (items, choices) |*item, choice| item.* = choice.model.searchItem();
    const hits = try search.search(arena, items, query, style);
    if (json) {
        for (hits) |hit| {
            const model = choices[hit.index].model;
            try render.writeAll(io, try std.json.Stringify.valueAlloc(arena, model, .{ .emit_null_optional_fields = false, .escape_unicode = true }));
            try render.writeAll(io, "\n");
        }
    } else if (hits.len == 0) {
        try render.printLine(io, "No matching models.");
    } else if (style == .list) {
        groupTableProviders(choices, hits);
        try table(arena, io, choices, hits);
    } else {
        for (hits) |hit| try render.printLine(io, try selectorLabel(arena, items[hit.index], false));
    }
}

test "render token counts at boundaries and binary rounding discontinuities" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const inputs = [_]?usize{ null, 0, 999, 1000, 1001, 1150, 1250, 999999, 1000000, 1048576, 1_000_000_000 };
    const expected = [_][]const u8{ "?", "0", "999", "1K", "1.0K", "1.1K", "1.3K", "1000.0K", "1M", "1.0M", "1000M" };
    for (inputs, expected) |n, out| try t.expectEqualStrings(out, try count(arena.allocator(), n));
}

const Name = struct {
    provider: []const u8,
    id: []const u8,

    fn from(item: search.Item) Name {
        return .{ .provider = item.provider, .id = item.id };
    }

    fn before(_: void, x: Name, y: Name) bool {
        if (std.mem.eql(u8, x.provider, y.provider)) return std.mem.order(u8, x.id, y.id) == .lt;
        return std.mem.order(u8, x.provider, y.provider) == .lt;
    }
};

/// A separate read-only diagnostic, never used by the model client.
/// Do not include an endpoint, a credential, or an unknown raw query in
/// the result, even if the caller supplied them elsewhere in the catalog.
pub fn explain(arena: Allocator, io: std.Io, models_in: []const models.Model, text: []const u8, provider: ?[]const u8, json: bool) !void {
    const items = try arena.alloc(search.Item, models_in.len);
    for (items, models_in) |*item, input| item.* = input.searchItem();
    var result = try @import("model_reference.zig").resolve(arena, items, .{ .text = text, .provider = provider });
    defer result.deinit();
    const status: []const u8 = switch (result.status) {
        .resolved => "resolved",
        .ambiguous => "ambiguous",
        .not_found => "not-found",
    };
    const model: ?Name = if (result.model) |i| Name.from(items[i]) else null;
    const candidates = try arena.alloc(Name, result.candidates.len);
    for (candidates, result.candidates) |*item, i| item.* = Name.from(items[i]);
    std.mem.sortUnstable(Name, candidates, {}, Name.before);
    const target: ?[]const u8 = if (result.target) |miss| miss.provider else null;
    if (json) {
        const detail = .{
            .status = status,
            .model = model,
            .candidates = if (result.status == .ambiguous) candidates else null,
            .thinkingLevel = result.thinking_level,
            .targetProvider = target,
        };
        try render.writeAll(io, try std.json.Stringify.valueAlloc(arena, detail, .{ .emit_null_optional_fields = false, .escape_unicode = true }));
        return render.writeAll(io, "\n");
    }
    if (model) |selected| {
        try render.printLine(io, try std.fmt.allocPrint(arena, "Model: {s}/{s}", .{ selected.provider, selected.id }));
        if (result.thinking_level) |level| try render.printLine(io, try std.fmt.allocPrint(arena, "Requested thinking: {s}", .{level}));
    } else if (candidates.len != 0) {
        try render.printLine(io, "Ambiguous model. Choose a provider:");
        for (candidates) |c| try render.printLine(io, try std.fmt.allocPrint(arena, "  {s}/{s}", .{ c.provider, c.id }));
    } else if (target) |p| {
        try render.printLine(io, try std.fmt.allocPrint(arena, "No catalog match for provider {s}.", .{p}));
    } else try render.printLine(io, "No catalog match.");
}
