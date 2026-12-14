//! Project model metadata from one exact npm archive without extraction,
//! npm, network access, credentials, or execution of anything in the tar.
const std = @import("std");
const c = @import("common.zig");
const Context = c.Context;

const digest = "84baa0ce0dd7e6434780d007a37f0b5ff7abd14de70e9b283bf6d64691aeefd2dc1f35eff79a0dd64b86c77c4904120ebb84dd11685b674a2cd81cfb0c4a27f2";
const target = "src/coding_agent/pi-models.json";
const Provider = struct { name: []const u8, api: []const u8, entry: []const u8 };
const providers = [_]Provider{
    .{ .name = "openai", .api = "openai-responses", .entry = "package/dist/providers/data/openai.json" },
    .{ .name = "anthropic", .api = "anthropic-messages", .entry = "package/dist/providers/data/anthropic.json" },
    .{ .name = "google", .api = "google-generative-ai", .entry = "package/dist/providers/data/google.json" },
};

pub fn catalog(ctx: Context, path: []const u8, write: bool) !void {
    const compressed = try ctx.read(path, 6_000_000);
    var hash: [64]u8 = undefined;
    std.crypto.hash.sha2.Sha512.hash(compressed, &hash, .{});
    const hex = std.fmt.bytesToHex(hash, .lower);
    if (!c.eql(&hex, digest)) return error.WrongPiAiArchiveSha512;

    // Never publish archive paths or unpack directories/symlinks. The exact
    // pinned registry payload is checked before any allocation to decompress it.
    var source = std.Io.Reader.fixed(compressed);
    var flate_buf: [std.compress.flate.max_window_len]u8 = undefined;
    var gzip = std.compress.flate.Decompress.init(&source, .gzip, &flate_buf);
    const tarball = try gzip.reader.allocRemaining(ctx.a, .limited(32 * 1024 * 1024));
    var bundle = std.Io.Reader.fixed(tarball);
    var name: [std.fs.max_path_bytes]u8 = undefined;
    var link: [std.fs.max_path_bytes]u8 = undefined;
    var it = std.tar.Iterator.init(&bundle, .{ .file_name_buffer = &name, .link_name_buffer = &link });
    var catalogs: [providers.len]?[]const u8 = @splat(null);
    while (try it.next()) |entry| {
        for (providers, 0..) |provider, i| {
            if (!c.eql(provider.entry, entry.name)) continue;
            if (entry.kind != .file or entry.size > 1_000_000 or catalogs[i] != null)
                return error.UnexpectedCatalogArchiveEntry;
            var item = std.Io.Writer.Allocating.init(ctx.a);
            defer item.deinit();
            try it.streamRemaining(entry, &item.writer);
            catalogs[i] = try item.toOwnedSlice();
            break;
        }
    }

    var rows = c.array(ctx.a);
    for (providers, catalogs) |provider, maybe_catalog| {
        const record = try c.field(try ctx.json(maybe_catalog orelse return error.MissingCatalogArchiveEntry), provider.api);
        if (record != .object) return error.InvalidProviderCatalog;
        for (record.object.keys(), record.object.values()) |key, item| {
            if (!c.hasPrefix(key, "chat:")) continue;
            const id = try c.string(try c.field(item, "id"));
            if (!c.eql(key["chat:".len..], id) or !c.eql(provider.name, try c.string(try c.field(item, "provider"))) or
                !c.eql(provider.api, try c.string(try c.field(item, "api"))))
                return error.InvalidProviderCatalog;
            var row = c.object();
            inline for (.{ "provider", "id", "name", "api", "input", "reasoning", "contextWindow", "maxTokens", "cost" }) |field|
                try c.set(&row, ctx.a, field, try c.field(item, field));
            if (item.object.get("thinkingLevelMap")) |map| try c.set(&row, ctx.a, "thinkingLevelMap", map);
            const limits = try c.field(item, "inputLimits");
            var input_limits = c.object();
            try c.set(&input_limits, ctx.a, "maxRequestBytes", try c.field(limits, "maxRequestBytes"));
            var images = c.object();
            try c.set(&images, ctx.a, "maxPerRequest", try c.field(try c.field(limits, "images"), "maxPerRequest"));
            try c.set(&input_limits, ctx.a, "images", images);
            try c.set(&row, ctx.a, "inputLimits", input_limits);
            try rows.array.append(row);
        }
    }
    if (rows.array.items.len != 82) return error.WrongProjectedCatalogSize;
    if (write) {
        var result = std.Io.Writer.Allocating.init(ctx.a);
        defer result.deinit();
        try result.writer.writeAll("[\n");
        for (rows.array.items, 0..) |row, i| {
            try result.writer.writeAll(try std.json.Stringify.valueAlloc(ctx.a, row, .{}));
            if (i + 1 < rows.array.items.len) try result.writer.writeByte(',');
            try result.writer.writeByte('\n');
        }
        try result.writer.writeAll("]\n");
        try ctx.finish(result.written(), target, true);
    } else {
        if (!c.jsonEql(rows, try ctx.json(try ctx.read(target, 1024 * 1024)))) return error.StaleFixture;
    }
    std.debug.print("Verified {d} Pi chat model records.\n", .{rows.array.items.len});
}
