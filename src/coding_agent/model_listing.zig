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
            try render.writeAll(io, try std.json.Stringify.valueAlloc(arena, model, .{ .emit_null_optional_fields = false }));
            try render.writeAll(io, "\n");
        }
    } else if (hits.len == 0) {
        try render.printLine(io, "No matching models.");
    } else if (style == .list) {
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
