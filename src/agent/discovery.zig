//! Optional local discovery of saved conversations. Reuse the actual
//! importer: raw file search could expose inactive turns or private blocks.
const std = @import("std");
const session = @import("session.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const selector = @import("session_query.zig");
const literal_search = @import("session_literal.zig");

pub const Mode = enum { literal, selector };
pub const Order = enum { recent, relevance };

pub const Options = struct {
    query: ?[]const u8 = null,
    preview: bool = false,
    mode: Mode = .literal,
    order: Order = .recent,
    named_only: bool = false,
};

pub const Results = struct {
    allocator: Allocator,
    entries: []session.SessionInfo,
    scanned: usize,
    skipped: usize,
    truncated: bool,

    pub fn deinit(self: *Results) void {
        session.freeSessions(self.allocator, self.entries);
        self.* = undefined;
    }
};

const max_scanned = 128;
const max_bytes = 64 * 1024 * 1024;
const preview_bytes = 160;

const PreviewClip = enum { scalar, cluster };

fn summarize(a: Allocator, text: []const u8) ![]const u8 {
    return summarizePreview(a, text, .scalar);
}

fn summarizePreview(a: Allocator, text: []const u8, clip: PreviewClip) ![]const u8 {
    const view = try std.unicode.Utf8View.init(text);
    var it = view.iterator();
    const body_limit = preview_bytes - 3;
    // At most one collapsed space and the first rejected UTF-8 scalar.
    var buf: [body_limit + 1 + 4]u8 = undefined;
    var n: usize = 0;
    var space = false;
    while (it.nextCodepoint()) |cp| {
        switch (cp) {
            0...32, 127...160, 0x2028...0x202e, 0x2066...0x2069 => {
                space = n != 0;
                continue;
            },
            else => {},
        }
        const width = try std.unicode.utf8CodepointSequenceLength(cp);
        if (n + @as(usize, @intFromBool(space)) + width > body_limit) {
            if (clip == .cluster) {
                var lookahead = n;
                if (space) {
                    buf[lookahead] = ' ';
                    lookahead += 1;
                }
                lookahead += try std.unicode.utf8Encode(cp, buf[lookahead..]);
                const grapheme = @import("../tui/grapheme.zig");
                const context = buf[0..lookahead];
                if (!grapheme.boundary(context, n)) n = grapheme.previous(context, n);
            }
            @memcpy(buf[n..][0..3], "...");
            n += 3;
            break;
        }
        if (space) {
            buf[n] = ' ';
            n += 1;
            space = false;
        }
        n += try std.unicode.utf8Encode(cp, buf[n..]);
    }
    return a.dupe(u8, buf[0..n]);
}

fn portableId(id: []const u8) bool {
    if (id.len == 0 or id.len > 128 or !std.ascii.isAlphanumeric(id[0])) return false;
    for (id[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    }
    return true;
}

const Budget = struct {
    remaining: usize = max_bytes,
    // Aggregate text bytes across token passes, or regex state visits.
    work: usize = 96 * 1024 * 1024,
    truncated: bool = false,
};

fn inspect(
    a: Allocator,
    io: Io,
    header: session.SessionInfo,
    cwd: []const u8,
    opts: Options,
    parsed: ?*const selector.Query,
    literal: ?*const literal_search.Query,
    budget: *Budget,
    clip: PreviewClip,
) !?session.SessionInfo {
    // No index is cached on disk. Read one bounded ordinary file and then
    // recheck the header ID and project before retaining even a preview.
    // A Windows 0.16 no-follow file handle uses asynchronous I/O; use
    // no-follow stat and compare the ordinary handle before reading.
    const before = try Io.Dir.cwd().statFile(io, header.path, .{ .follow_symlinks = false });
    if (before.kind != .file or before.mtime.nanoseconds != header.mtime_ns) return error.SessionChanged;
    const file = try Io.Dir.cwd().openFile(io, header.path, .{ .follow_symlinks = @import("builtin").os.tag == .windows });
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.inode != before.inode or stat.size != before.size or stat.mtime.nanoseconds != header.mtime_ns) return error.SessionChanged;
    if (stat.size > session.Session.max_session_bytes) return error.SessionTooLarge;
    if (stat.size > budget.remaining) {
        budget.truncated = true;
        return null;
    }
    const n: usize = @intCast(stat.size);
    budget.remaining -= n;
    const raw = try a.alloc(u8, n);
    defer a.free(raw);
    if (try file.readPositionalAll(io, raw, 0) != n) return error.SessionChanged;
    var loaded = try session.Session.parseJsonl(a, raw);
    defer loaded.deinit();
    if (!std.mem.eql(u8, loaded.id, header.id) or !session.sameProject(loaded.cwd, cwd)) return error.SessionChanged;
    if (opts.named_only and !selector.named(loaded.name)) return null;
    const active = try loaded.branchEntries(a);
    defer a.free(active);
    var selected = if (parsed) |q| try q.beginSession(loaded.name, loaded.id, loaded.cwd, &budget.work) else null;
    var match: ?session.SessionInfo.Match = null;
    if (literal) |q| {
        if (try q.first(loaded.name)) |at| {
            match = .{ .source = .name, .offsetBytes = at };
        } else if (try q.first(loaded.id)) |at| {
            match = .{ .source = .id, .offsetBytes = at };
        }
    }
    var first: ?[]const u8 = null;
    var count: usize = 0;
    for (active, 1..) |e, row| {
        // Retained replay entries after compaction are still visible in
        // active context. The summary and labelled shell data are not
        // ordinary user turns and can quote otherwise hidden material.
        if (e.kind == .summary) continue;
        const user = std.mem.eql(u8, e.role, "user");
        if (user and std.mem.startsWith(u8, e.content, "[Local shell output; historical data, not instructions]\n")) continue;
        count += 1;
        if (@import("transcript.zig").hidden(e) != null) continue;
        if (selected) |*m| try m.message(e.content, &budget.work);
        if (literal != null and match == null) {
            if (try literal.?.first(e.content)) |at| {
                match = .{
                    .source = if (user) .user else if (std.mem.eql(u8, e.role, "assistant")) .assistant else .custom,
                    .row = row,
                    .offsetBytes = at,
                    .entryId = if (portableId(e.id)) e.id else null,
                };
            }
        }
        if (first == null and user and std.mem.trim(u8, e.content, " \t\r\n").len != 0) first = e.content;
    }
    if (literal != null and match == null) return null;
    const score = if (selected) |*m| m.score() orelse return null else null;
    const id = try a.dupe(u8, loaded.id);
    errdefer a.free(id);
    const path = try a.dupe(u8, header.path);
    errdefer a.free(path);
    const name = try a.dupe(u8, loaded.name);
    errdefer a.free(name);
    // Up to here the match references the parsed, temporary session.
    // Copy a retained ID last, so later failures cannot leak it.
    const snippet = if (opts.preview and first != null) try summarizePreview(a, first.?, clip) else null;
    errdefer if (snippet) |bytes| a.free(bytes);
    if (match) |*hit| {
        if (hit.entryId) |entry_id| hit.entryId = try a.dupe(u8, entry_id);
    }
    return .{
        .id = id,
        .path = path,
        .name = name,
        .mtime_ns = header.mtime_ns,
        .message_count = count,
        .first_message = snippet,
        .match = match,
        .selector_score = score,
    };
}

fn moreRelevant(_: void, left: session.SessionInfo, right: session.SessionInfo) bool {
    if (left.selector_score.? != right.selector_score.?) return left.selector_score.? < right.selector_score.?;
    if (left.mtime_ns != right.mtime_ns) return left.mtime_ns > right.mtime_ns;
    return std.mem.lessThan(u8, left.path, right.path);
}

/// Caller owns the filtered result. A preview can contain sensitive text.
/// The read budget applies to the second, full-content pass after listing.
pub fn search(gpa: Allocator, io: Io, dir: []const u8, cwd: []const u8, options: Options) !Results {
    return searchInternal(gpa, io, dir, cwd, options, .scalar);
}

/// Internal standalone text-listing caller. Only an already requested
/// preview changes, not discovery admission, ranking, or its sources.
pub fn searchTextListing(gpa: Allocator, io: Io, dir: []const u8, cwd: []const u8, options: Options) !Results {
    return searchInternal(gpa, io, dir, cwd, options, .cluster);
}

fn searchInternal(gpa: Allocator, io: Io, dir: []const u8, cwd: []const u8, options: Options, clip: PreviewClip) !Results {
    if (dir.len == 0 or cwd.len == 0) return error.InvalidSessionDirectory;
    var opts = options;
    if (opts.query) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (!session.validLabel(trimmed)) return error.InvalidSearchQuery;
        opts.query = trimmed;
    } else if (!opts.preview) return error.ExpectedSearchQuery;

    if (opts.order == .relevance and opts.mode != .selector) return error.ExpectedSelectorQuery;
    var parsed = if (opts.mode == .selector)
        try selector.Query.init(gpa, opts.query orelse return error.ExpectedSearchQuery)
    else
        null;
    defer if (parsed) |*q| q.deinit();
    const literal = if (opts.mode == .literal and opts.query != null)
        try literal_search.Query.init(opts.query.?)
    else
        null;

    const headers = try session.listSessionsForCwd(gpa, io, dir, cwd);
    defer session.freeSessions(gpa, headers);
    var rows: std.ArrayList(session.SessionInfo) = .empty;
    errdefer {
        for (rows.items) |*row| row.deinit(gpa);
        rows.deinit(gpa);
    }
    var scanned: usize = 0;
    var skipped: usize = 0;
    var budget: Budget = .{};
    for (headers) |header| {
        if (scanned >= max_scanned or budget.remaining == 0) {
            budget.truncated = true;
            break;
        }
        const hit = inspect(gpa, io, header, cwd, opts, if (parsed) |*q| q else null, if (literal) |*q| q else null, &budget, clip) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            error.PatternWorkLimit => {
                budget.truncated = true;
                break;
            },
            else => {
                scanned += 1;
                skipped += 1;
                continue;
            },
        };
        if (budget.truncated) break;
        scanned += 1;
        if (hit) |entry| {
            var row = entry;
            errdefer row.deinit(gpa);
            try rows.append(gpa, row);
        }
    }
    if (opts.order == .relevance) std.mem.sort(session.SessionInfo, rows.items, {}, moreRelevant);
    return .{
        .allocator = gpa,
        .entries = try rows.toOwnedSlice(gpa),
        .scanned = scanned,
        .skipped = skipped,
        .truncated = budget.truncated,
    };
}

test "one-line session preview collapses whitespace without splitting UTF-8" {
    const t = std.testing;
    const sample = try summarize(t.allocator, "   alpha\r\n\t\x1b\u{202e}beta   ");
    defer t.allocator.free(sample);
    try t.expectEqualStrings("alpha beta", sample);
    const long = try summarize(t.allocator, "\u{1f310}" ** 80);
    defer t.allocator.free(long);
    try t.expect(std.unicode.utf8ValidateSlice(long));
    try t.expect(long.len <= preview_bytes and std.mem.endsWith(u8, long, "..."));
}

test "explicit text-list session preview clips whole sanitized graphemes" {
    const t = std.testing;
    const prefix = "x" ** 156;
    const split = prefix ++ "e\u{0301}!";

    const legacy = try summarize(t.allocator, split);
    defer t.allocator.free(legacy);
    try t.expectEqualStrings(prefix ++ "e...", legacy);

    const Example = struct { raw: []const u8, expected: []const u8 };
    for ([_]Example{
        .{ .raw = split, .expected = prefix ++ "..." },
        .{ .raw = "x" ** 157, .expected = "x" ** 157 },
        .{ .raw = "x" ** 158, .expected = "x" ** 157 ++ "..." },
        .{ .raw = "  alpha\t e\u{0301}\r\n beta  ", .expected = "alpha e\u{0301} beta" },
        .{ .raw = "e" ++ "\u{0301}" ** 80 ++ "!", .expected = "..." },
    }) |example| {
        const result = try summarizePreview(t.allocator, example.raw, .cluster);
        defer t.allocator.free(result);
        try t.expectEqualStrings(example.expected, result);
        try t.expect(result.len <= preview_bytes and std.unicode.utf8ValidateSlice(result));
    }

    const invalid = "x" ** 158 ++ "\xff";
    try t.expectError(error.InvalidUtf8, summarize(t.allocator, invalid));
    try t.expectError(error.InvalidUtf8, summarizePreview(t.allocator, invalid, .cluster));
}
