//! In-process text search, without starting a shell or installing utilities.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const tool = @import("tools.zig");
const pattern = @import("pattern.zig");
const Glob = @import("path_glob.zig").Glob;
const max_bytes = @import("files.zig").max_bytes;

pub const Search = struct {
    pattern: []const u8,
    path: []const u8 = ".",
    glob: ?[]const u8 = null,
    ignoreCase: bool = false,
    literal: bool = false,
    context: usize = 0,
    limit: ?usize = null,
};

const Output = struct {
    gpa: Allocator,
    max_matches: usize,
    matches: usize = 0,
    remaining_regex_states: usize = 128 * 1024 * 1024,
    clipped: bool = false,
    skipped: usize = 0,
    buf: std.ArrayList(u8) = .empty,

    fn append(self: *Output, text: []const u8) !void {
        if (self.clipped or text.len + self.buf.items.len > max_bytes) {
            self.clipped = true;
            return;
        }
        try self.buf.appendSlice(self.gpa, text);
    }

    fn line(self: *Output, path: []const u8, number: usize, text: []const u8, hit: bool) !void {
        var end = @min(text.len, 500);
        while (end > 0 and end < text.len and text[end] & 0xc0 == 0x80) end -= 1;
        const mark: u8 = if (hit) ':' else '-';
        const row = try std.fmt.allocPrint(self.gpa, "{s}{c}{d}{c}{s}{s}\n", .{
            path, mark, number, mark, text[0..end], if (end < text.len) " [line truncated]" else "",
        });
        defer self.gpa.free(row);
        try self.append(row);
    }

    fn finish(self: *Output, query: []const u8, find: bool) ![]u8 {
        if (self.matches == 0) {
            try self.append(if (find) "No files matching " else "No matches for ");
            try self.append(query);
        }
        if (self.clipped) try self.buf.appendSlice(self.gpa, "\n[50 KiB output limit reached]");
        if (self.matches == self.max_matches) try self.buf.appendSlice(self.gpa, "\n[Result limit reached]");
        if (self.skipped > 0) {
            const note = try std.fmt.allocPrint(self.gpa, "\n[{d} inaccessible, binary or oversized file(s) skipped]", .{self.skipped});
            defer self.gpa.free(note);
            try self.buf.appendSlice(self.gpa, note);
        }
        return self.buf.toOwnedSlice(self.gpa);
    }
};

const Ignore = struct {
    depth: usize,
    base: usize,
    rules: []u8,

    fn load(ctx: tool.ToolContext, dir: Io.Dir, depth: usize, base: usize) !?Ignore {
        const info = dir.statFile(ctx.io, ".gitignore", .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        if (info.kind != .file) return null;
        const data = try dir.readFileAlloc(ctx.io, ".gitignore", ctx.gpa, .limited(256 * 1024));
        return .{ .depth = depth, .base = base, .rules = data };
    }

    fn matches(rules: []const Ignore, entry: Io.Dir.Walker.Entry) bool {
        // Do not traverse repository internals or common dependency caches.
        for ([_][]const u8{ ".git", "node_modules", ".zig-cache", "zig-cache" }) |name| {
            if (std.mem.eql(u8, entry.basename, name)) return true;
        }
        var ignored = false;
        for (rules) |scope| {
            var lines = std.mem.splitScalar(u8, scope.rules, '\n');
            while (lines.next()) |raw| {
                var rule = std.mem.trimEnd(u8, raw, "\r \t");
                if (rule.len == 0 or rule[0] == '#') continue;
                const negated = rule[0] == '!';
                if (negated) rule = rule[1..];
                if (std.mem.endsWith(u8, rule, "/")) {
                    if (entry.kind != .directory) continue;
                    rule = rule[0 .. rule.len - 1];
                }
                const relative = std.mem.indexOfScalar(u8, rule, '/') != null;
                if (std.mem.startsWith(u8, rule, "/")) rule = rule[1..];
                if (rule.len == 0) continue;
                if (pattern.globMatch(rule, if (relative) entry.path[scope.base..] else entry.basename)) ignored = !negated;
            }
        }
        return ignored;
    }
};

pub fn execute(ctx: tool.ToolContext, args: Search, find: bool) ![]u8 {
    if (std.mem.indexOfScalar(u8, args.path, 0) != null) return error.InvalidPath;
    const limit = args.limit orelse if (find) @as(usize, 1000) else 100;
    if (limit == 0 or limit > 100_000) return error.InvalidLimit;
    if (args.context > 32) return error.MaximumContext32;
    if (args.pattern.len == 0) return error.EmptyPattern;
    var temp = std.heap.ArenaAllocator.init(ctx.gpa);
    defer temp.deinit();
    const located = try @import("tool_path.zig").existing(temp.allocator(), ctx.io, ctx.cwd, ctx.tool_home, args.path);
    const root = located.full;
    const raw_glob = if (find) args.pattern else args.glob;
    var filter = if (raw_glob) |raw| try Glob.init(ctx.gpa, raw, find) else null;
    defer if (filter) |*glob| glob.deinit();
    const absolute = if (filter != null and filter.?.absolute) try std.fs.path.resolve(ctx.gpa, &.{root}) else null;
    defer if (absolute) |p| ctx.gpa.free(p);
    var matcher = if (find) null else try pattern.Matcher.init(ctx.gpa, args.pattern, args.literal, args.ignoreCase);
    defer if (matcher) |*m| m.deinit();
    var out = Output{ .gpa = ctx.gpa, .max_matches = limit };
    defer out.buf.deinit(ctx.gpa);
    const stat = try Io.Dir.cwd().statFile(ctx.io, root, .{});
    if (!find and stat.kind == .file) {
        try scan(ctx, Io.Dir.cwd(), root, located.spelling, matcher.?, args.context, &out);
        return out.finish(args.pattern, false);
    }
    if (stat.kind != .directory) return error.ExpectedDirectory;
    var dir = try Io.Dir.cwd().openDir(ctx.io, root, .{ .iterate = true });
    defer dir.close(ctx.io);
    var walker = try dir.walkSelectively(ctx.gpa);
    defer {
        while (walker.stack.items.len > 0) walker.leave(ctx.io);
        walker.deinit();
    }
    var ignores: std.ArrayList(Ignore) = .empty;
    defer {
        for (ignores.items) |rule| ctx.gpa.free(rule.rules);
        ignores.deinit(ctx.gpa);
    }
    try ignores.ensureUnusedCapacity(ctx.gpa, 1);
    if (try Ignore.load(ctx, dir, 0, 0)) |root_ignore| ignores.appendAssumeCapacity(root_ignore);

    while (out.matches < limit and !out.clipped) {
        const e = try walker.next(ctx.io) orelse break;
        if (e.kind != .file and e.kind != .directory) continue;
        const depth = e.depth();
        while (ignores.getLastOrNull()) |scope| {
            if (scope.depth < depth) break;
            ctx.gpa.free(ignores.pop().?.rules);
        }
        if (Ignore.matches(ignores.items, e)) continue;
        if (e.kind == .directory) {
            if (depth > 128) return error.DirectoryTooDeep;
            try walker.enter(ctx.io, e);
            const child = walker.stack.getLast().iter.reader.dir;
            try ignores.ensureUnusedCapacity(ctx.gpa, 1);
            if (try Ignore.load(ctx, child, depth, e.path.len + 1)) |rules| ignores.appendAssumeCapacity(rules);
        }
        if (!std.unicode.utf8ValidateSlice(e.path)) {
            out.skipped += 1;
            continue;
        }
        if (!find and e.kind != .file) continue;
        if (filter) |*glob| {
            const full = if (absolute) |base| try std.fs.path.join(ctx.gpa, &.{ base, e.path }) else null;
            defer if (full) |p| ctx.gpa.free(p);
            if (!try glob.matches(full orelse e.path)) continue;
        }
        if (find) {
            try out.append(e.path);
            try out.append(if (e.kind == .directory) "/\n" else "\n");
            out.matches += 1;
        } else {
            try scan(ctx, e.dir, e.basename, e.path, matcher.?, args.context, &out);
        }
    }
    return out.finish(args.pattern, find);
}

fn scan(ctx: tool.ToolContext, dir: Io.Dir, path: []const u8, display: []const u8, matcher: pattern.Matcher, context: usize, out: *Output) !void {
    const raw = dir.readFileAlloc(ctx.io, path, ctx.gpa, .limited(8 * 1024 * 1024)) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            out.skipped += 1;
            return;
        },
    };
    defer ctx.gpa.free(raw);
    if (std.mem.indexOfScalar(u8, raw, 0) != null or !std.unicode.utf8ValidateSlice(raw)) {
        out.skipped += 1;
        return;
    }
    var history: [32][]const u8 = undefined;
    var previous: usize = 0;
    var through: usize = 0;
    var number: usize = 0;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        if (out.clipped or (out.matches >= out.max_matches and number >= through)) break;
        if (line.len == 0 and lines.index == null) break;
        number += 1;
        const text = std.mem.trimEnd(u8, line, "\r");
        const hit = out.matches < out.max_matches and try matcher.search(text, &out.remaining_regex_states);
        if (hit) {
            var start = @max(previous + 1, number -| context);
            while (start < number) : (start += 1) try out.line(display, start, history[start % history.len], false);
            out.matches += 1;
            through = number + context;
        }
        if (number <= through) {
            try out.line(display, number, text, hit);
            previous = number;
        }
        history[number % history.len] = text;
    }
}
