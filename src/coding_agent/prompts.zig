//! Pi prompt templates, shell-style positional parameters and legacy {{var}} expansion.
const std = @import("std");
const Io = std.Io;
const markdown = @import("markdown.zig");
const Allocator = std.mem.Allocator;

pub const PromptTemplate = struct {
    name: []const u8,
    path: []const u8,
    content: []const u8,

    pub fn deinit(self: *PromptTemplate, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        gpa.free(self.path);
        gpa.free(self.content);
        self.* = undefined;
    }
};

/// Discover ~/.pi/agent/prompts/*.md and <cwd>/.pi/prompts/*.md
pub fn discover(gpa: std.mem.Allocator, io: Io, cwd: []const u8, agent_dir: ?[]const u8) ![]PromptTemplate {
    return discoverTrusted(gpa, io, cwd, agent_dir, true);
}

pub fn discoverTrusted(gpa: Allocator, io: Io, cwd: []const u8, agent_dir: ?[]const u8, trusted: bool) ![]PromptTemplate {
    var list: std.ArrayList(PromptTemplate) = .empty;
    errdefer {
        for (list.items) |*p| p.deinit(gpa);
        list.deinit(gpa);
    }

    if (agent_dir) |ad| {
        const p = try std.fs.path.join(gpa, &.{ ad, "prompts" });
        defer gpa.free(p);
        try scanDir(gpa, io, p, &list);
    }
    if (trusted) {
        const p = try std.fs.path.join(gpa, &.{ cwd, ".pi", "prompts" });
        defer gpa.free(p);
        try scanDir(gpa, io, p, &list);
    }
    return try list.toOwnedSlice(gpa);
}

pub fn scanDir(gpa: std.mem.Allocator, io: Io, dir_path: []const u8, out: *std.ArrayList(PromptTemplate)) !void {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.SymLinkLoop => return,
        else => return err,
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".md")) continue;
        if (out.items.len >= 512) return error.TooManyTemplates;
        const full = try std.fs.path.join(gpa, &.{ dir_path, entry.name });
        defer gpa.free(full);
        try out.ensureUnusedCapacity(gpa, 1);
        out.appendAssumeCapacity(try loadFile(gpa, io, full));
    }
}

pub fn loadFile(gpa: Allocator, io: Io, path: []const u8) !PromptTemplate {
    if (!std.mem.endsWith(u8, path, ".md")) return error.ExpectedMarkdown;
    const name = try gpa.dupe(u8, std.fs.path.stem(path));
    errdefer gpa.free(name);
    const full = try gpa.dupe(u8, path);
    errdefer gpa.free(full);
    const content = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(512 * 1024));
    errdefer gpa.free(content);
    if (!std.unicode.utf8ValidateSlice(content)) return error.InvalidMarkdown;
    return .{ .name = name, .path = full, .content = content };
}

/// Quotes start only at token boundaries; inside them only the matching quote
/// may be escaped. An unclosed quote is a literal, not an instruction to a shell.
pub fn parseCommandArgs(arena: Allocator, raw: []const u8) ![]const []const u8 {
    var tokens: std.ArrayList([]const u8) = .empty;
    var pos: usize = 0;
    while (pos < raw.len) {
        if (std.ascii.isWhitespace(raw[pos])) {
            pos += 1;
            continue;
        }
        var token: std.ArrayList(u8) = .empty;
        const quote = raw[pos];
        if (quote == '\'' or quote == '"') {
            const start = pos;
            pos += 1;
            while (pos < raw.len and raw[pos] != quote) : (pos += 1) {
                if (raw[pos] == '\\' and pos + 1 < raw.len and raw[pos + 1] == quote) pos += 1;
                try token.append(arena, raw[pos]);
            }
            if (pos < raw.len) {
                pos += 1;
            } else {
                pos = start;
                token.clearRetainingCapacity();
            }
        }
        while (pos < raw.len and !std.ascii.isWhitespace(raw[pos])) : (pos += 1) try token.append(arena, raw[pos]);
        try tokens.append(arena, token.items);
    }
    return tokens.items;
}

fn natural(raw: []const u8) ?usize {
    if (raw.len == 0) return null;
    for (raw) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(usize, raw, 10) catch std.math.maxInt(usize);
}

fn lookup(target: []const u8, args: []const []const u8, all: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, target, "@") or std.mem.eql(u8, target, "ARGUMENTS")) return all;
    const n = natural(target) orelse return null;
    return if (n == 0 or n > args.len) "" else args[n - 1];
}

fn braced(arena: Allocator, expression: []const u8, args: []const []const u8, all: []const u8) !?[]const u8 {
    if (std.mem.indexOf(u8, expression, ":-")) |i| {
        const value = lookup(expression[0..i], args, all) orelse return null;
        return if (value.len == 0) expression[i + 2 ..] else value;
    }
    if (!std.mem.startsWith(u8, expression, "@:")) return null;
    const tail = expression[2..];
    const colon = std.mem.indexOfScalar(u8, tail, ':');
    const start = (natural(tail[0 .. colon orelse tail.len]) orelse return null) -| 1;
    const length = if (colon) |i| natural(tail[i + 1 ..]) orelse return null else args.len;
    if (start >= args.len) return "";
    return try std.mem.join(arena, " ", args[start..@min(start +| length, args.len)]);
}

/// Single pass: argument text containing other placeholders is never expanded.
/// Bound the expanded prompt to avoid accidental quadratic memory growth.
pub fn substituteArgs(gpa: Allocator, template: []const u8, args: []const []const u8) ![]u8 {
    const max = 2 * 1024 * 1024;
    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    const all = try std.mem.join(tmp.allocator(), " ", args);
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(gpa);
    var no_more_braces = false;
    var i: usize = 0;
    while (i < template.len) {
        if (output.items.len >= max) return error.PromptTooLarge;
        if (template[i] == '$' and i + 1 < template.len) {
            var end = i + 1;
            var value: ?[]const u8 = null;
            if (template[end] == '{') {
                if (!no_more_braces) {
                    if (std.mem.indexOfScalarPos(u8, template, end + 1, '}')) |close| {
                        value = try braced(tmp.allocator(), template[end + 1 .. close], args, all);
                        end = close + 1;
                        if (value == null) value = template[i..end];
                    } else no_more_braces = true;
                }
            } else {
                if (template[end] == '@') {
                    end += 1;
                } else if (std.mem.startsWith(u8, template[end..], "ARGUMENTS")) {
                    end += "ARGUMENTS".len;
                } else while (end < template.len and std.ascii.isDigit(template[end])) end += 1;
                value = lookup(template[i + 1 .. end], args, all);
            }
            if (value) |v| {
                if (v.len > max - output.items.len) return error.PromptTooLarge;
                try output.appendSlice(gpa, v);
                i = end;
                continue;
            }
        }
        try output.append(gpa, template[i]);
        i += 1;
    }
    return output.toOwnedSlice(gpa);
}

pub fn invoke(gpa: Allocator, template: PromptTemplate, raw: []const u8, cwd: []const u8, model: []const u8, provider: []const u8) ![]u8 {
    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    const a = tmp.allocator();
    const body = markdown.parse(template.content).body;
    const legacy = try expand(a, body, &.{ "cwd", "model", "provider" }, &.{ cwd, model, provider });
    return substituteArgs(gpa, legacy, try parseCommandArgs(a, raw));
}

/// Expand {{key}} placeholders using vars map (linear search).
pub fn expand(gpa: std.mem.Allocator, template: []const u8, keys: []const []const u8, values: []const []const u8) ![]u8 {
    std.debug.assert(keys.len == values.len);
    const max = 2 * 1024 * 1024;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    var i: usize = 0;
    while (i < template.len) {
        if (out.items.len >= max) return error.PromptTooLarge;
        if (template[i] == '{' and i + 1 < template.len and template[i + 1] == '{') {
            const start = i + 2;
            const end = std.mem.indexOfPos(u8, template, start, "}}") orelse {
                if (template.len - i > max - out.items.len) return error.PromptTooLarge;
                try out.appendSlice(gpa, template[i..]);
                break;
            };
            const key = std.mem.trim(u8, template[start..end], " \t");
            var replaced = false;
            for (keys, values) |k, v| {
                if (std.mem.eql(u8, k, key)) {
                    if (v.len > max - out.items.len) return error.PromptTooLarge;
                    try out.appendSlice(gpa, v);
                    replaced = true;
                    break;
                }
            }
            if (!replaced) {
                if (end + 2 - i > max - out.items.len) return error.PromptTooLarge;
                try out.appendSlice(gpa, template[i .. end + 2]);
            }
            i = end + 2;
        } else {
            try out.append(gpa, template[i]);
            i += 1;
        }
    }
    return try out.toOwnedSlice(gpa);
}

pub fn findByName(templates: []const PromptTemplate, name: []const u8) ?PromptTemplate {
    for (templates) |t| {
        if (std.mem.eql(u8, t.name, name)) return t;
    }
    return null;
}

test "expand placeholders" {
    const gpa = std.testing.allocator;
    const keys = [_][]const u8{ "name", "cwd" };
    const values = [_][]const u8{ "pi", "/tmp" };
    const out = try expand(gpa, "Hello {{name}} in {{cwd}}!", &keys, &values);
    defer gpa.free(out);
    try std.testing.expectEqualStrings("Hello pi in /tmp!", out);
}

test "discover prompt templates" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..n];

    const pdir = try std.fs.path.join(gpa, &.{ root, ".pi", "prompts" });
    defer gpa.free(pdir);
    try std.Io.Dir.cwd().createDirPath(io, pdir);
    const pf = try std.fs.path.join(gpa, &.{ pdir, "greet.md" });
    defer gpa.free(pf);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = pf, .data = "Hi {{name}}" });

    const templates = try discover(gpa, io, root, null);
    defer {
        for (templates) |*t| {
            var mut = t.*;
            mut.deinit(gpa);
        }
        gpa.free(templates);
    }
    try std.testing.expectEqual(@as(usize, 1), templates.len);
    try std.testing.expectEqualStrings("greet", templates[0].name);
}

test "Pi template quoting, escaped quotes, literal apostrophes and nonrecursive defaults" {
    var tmp = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer tmp.deinit();
    const a = tmp.allocator();
    const words = try parseCommandArgs(a,
        \\"two words" doesn't '' "say \"hi\"" $2 'unclosed word
    );
    try std.testing.expectEqual(@as(usize, 7), words.len);
    try std.testing.expectEqualStrings("say \"hi\"", words[3]);
    try std.testing.expectEqualStrings("'unclosed", words[5]);
    const result = try substituteArgs(a, "$1|$2|${3:-none}|${@:4:2}|${@:6}|$19|$HOME", words);
    try std.testing.expectEqualStrings("two words|doesn't|none|say \"hi\" $2|'unclosed word||$HOME", result);
    try std.testing.expectEqualStrings("empty", try substituteArgs(a, "${ARGUMENTS:-empty}", &.{}));
    try std.testing.expectEqualStrings("a b|a b|a", try substituteArgs(a, "$@|$ARGUMENTS|${@:0:1}", &.{ "a", "b" }));
}
