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

const max_configured = 32;
const configured_byte_limit = 2 * 1024 * 1024;

fn configuredPromptPath(path: []const u8) bool {
    if (path.len == 0 or path.len > 384 or !std.mem.endsWith(u8, path, ".md")) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    var count: usize = 0;
    while (parts.next()) |part| {
        count += 1;
        if (count > 8 or part.len == 0 or part.len > 96 or !std.ascii.isAlphanumeric(part[0]) or part[part.len - 1] == '.') return false;
        for (part) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-' and ch != '.') return false;
        // Reject DOS device components on every platform so a config is portable.
        const stem = part[0 .. std.mem.indexOfScalar(u8, part, '.') orelse part.len];
        for ([_][]const u8{ "con", "prn", "aux", "nul" }) |device| if (std.ascii.eqlIgnoreCase(stem, device)) return false;
        if (stem.len == 4 and (std.ascii.eqlIgnoreCase(stem[0..3], "com") or
            std.ascii.eqlIgnoreCase(stem[0..3], "lpt")) and std.ascii.isDigit(stem[3])) return false;
    }
    return true;
}

/// Open the same ordinary file that is read. Neither directory hops nor
/// the leaf are followed, and a descriptor is checked before reading.
fn readConfigured(gpa: Allocator, io: Io, dir: Io.Dir, name: []const u8, limit: usize, optional: bool) !?[]u8 {
    const entry = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => if (optional) return null else return error.ConfiguredPromptMissing,
        else => return err,
    };
    if (entry.kind != .file) {
        if (optional) return null;
        return error.ConfiguredPromptNotOrdinaryFile;
    }
    var file = try dir.openFile(io, name, .{ .allow_directory = false, .follow_symlinks = false });
    defer file.close(io);
    // Zig 0.16 Threaded opens these Windows handles asynchronously to keep
    // the reparse point closed. Preserve that mode in its positional reader.
    if (@import("builtin").os.tag == .windows) file.flags.nonblocking = true;
    const opened = try file.stat(io);
    if (opened.kind != .file) return error.ConfiguredPromptNotOrdinaryFile;
    if (opened.size > limit) return error.ConfiguredPromptTooLarge;
    var buffer: [8192]u8 = undefined;
    var reader: Io.File.Reader = .init(file, io, &buffer);
    return try reader.interface.allocRemaining(gpa, .limited(limit));
}

fn readConfiguredPath(gpa: Allocator, io: Io, dir: Io.Dir, path: []const u8, limit: usize) ![]u8 {
    if (std.mem.indexOfScalar(u8, path, '/')) |cut| {
        const next = try dir.openDir(io, path[0..cut], .{ .follow_symlinks = false });
        defer next.close(io);
        return readConfiguredPath(gpa, io, next, path[cut + 1 ..], limit);
    }
    return (try readConfigured(gpa, io, dir, path, limit, false)) orelse return error.ConfiguredPromptMissing;
}

/// An opt-in list of exact inert Markdown files, relative to this known
/// settings scope. Defaults, external paths and pattern support are separate.
pub fn loadConfigured(gpa: Allocator, io: Io, base: []const u8) ![]PromptTemplate {
    const dir = Io.Dir.cwd().openDir(io, base, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.SymLinkLoop => return &.{},
        else => return err,
    };
    defer dir.close(io);
    const raw = (try readConfigured(gpa, io, dir, "settings.json", 1024 * 1024, true)) orelse return &.{};
    defer gpa.free(raw);
    const bom = "\xef\xbb\xbf";
    const source = if (std.mem.startsWith(u8, raw, bom)) raw[bom.len..] else raw;
    var cfg = try std.json.parseFromSlice(std.json.Value, gpa, source, .{});
    defer cfg.deinit();
    if (cfg.value != .object) return error.InvalidSettings;
    const list = cfg.value.object.get("prompts") orelse return &.{};
    if (list != .array or list.array.items.len > max_configured) return error.InvalidConfiguredPromptList;

    var templates: std.ArrayList(PromptTemplate) = .empty;
    errdefer {
        for (templates.items) |*item| item.deinit(gpa);
        templates.deinit(gpa);
    }
    var remaining: usize = configured_byte_limit;
    for (list.array.items) |item| {
        if (item != .string or !configuredPromptPath(item.string)) return error.InvalidConfiguredPromptPath;
        const path = item.string;
        const full = try std.fs.path.join(gpa, &.{ base, path });
        errdefer gpa.free(full);
        const name = try gpa.dupe(u8, std.fs.path.stem(path));
        errdefer gpa.free(name);
        const text = try readConfiguredPath(gpa, io, dir, path, @min(512 * 1024, remaining));
        errdefer gpa.free(text);
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidMarkdown;
        remaining -= text.len;
        try templates.append(gpa, .{ .name = name, .path = full, .content = text });
    }
    return templates.toOwnedSlice(gpa);
}

test "configured prompt paths accept portable exact relative Markdown only" {
    const t = std.testing;
    for ([_][]const u8{ "note.md", "notes/Review-v2.md", "templates/v2.0/guide_2.md" }) |path| try t.expect(configuredPromptPath(path));
    for ([_][]const u8{
        "",            "/base/path.md", "C:note.md",      "../note.md",           "v/../note.md",     "./note.md",   "v\\note.md",
        "!name.md",    "+name.md",      "-name.md",       "notes/*.md",           "note.txt",         "notes//a.md", "con.md",
        "AUX/note.md", "com3.md",       "notes./name.md", "a/b/c/d/e/f/g/h/i.md", ".hidden/guide.md",
    }) |path| try t.expect(!configuredPromptPath(path));
}

const spaceWidth = @import("../agent/command_space.zig").width;

pub fn nameLength(raw: []const u8) usize {
    for (0..raw.len) |i| if (spaceWidth(raw[i..]) != 0) return i;
    return raw.len;
}

/// Quotes start only at token boundaries; inside them only the matching quote
/// may be escaped. An unclosed quote is a literal, not an instruction to a shell.
pub fn parseCommandArgs(arena: Allocator, raw: []const u8) ![]const []const u8 {
    var tokens: std.ArrayList([]const u8) = .empty;
    var pos: usize = 0;
    while (pos < raw.len) {
        const skipped = spaceWidth(raw[pos..]);
        if (skipped != 0) {
            pos += skipped;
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
        while (pos < raw.len and spaceWidth(raw[pos..]) == 0) : (pos += 1) try token.append(arena, raw[pos]);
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

fn digits(raw: []const u8) usize {
    var i: usize = 0;
    while (i < raw.len and std.ascii.isDigit(raw[i])) : (i += 1) {}
    return i;
}

fn targetLength(raw: []const u8) usize {
    if (std.mem.startsWith(u8, raw, "@")) return 1;
    if (std.mem.startsWith(u8, raw, "ARGUMENTS")) return "ARGUMENTS".len;
    return digits(raw);
}

const Replacement = struct { value: []const u8, consumed: usize };

/// Match only a valid prefix following `${`. A malformed brace does not
/// swallow later tokens. Search for a closing brace only after matching a
/// valid default prefix; a failed search covers the rest of the template.
fn braced(arena: Allocator, raw: []const u8, args: []const []const u8, all: []const u8, exhausted: *bool) !?Replacement {
    const key = targetLength(raw);
    if (key == 0) return null;
    if (std.mem.startsWith(u8, raw[key..], ":-")) {
        const end = std.mem.indexOfScalarPos(u8, raw, key + 2, '}') orelse {
            exhausted.* = true;
            return null;
        };
        const value = lookup(raw[0..key], args, all) orelse unreachable;
        return .{ .value = if (value.len == 0) raw[key + 2 .. end] else value, .consumed = end + 1 };
    }
    if (!std.mem.startsWith(u8, raw, "@:")) return null;
    var i = 2 + digits(raw[2..]);
    const start = (natural(raw[2..i]) orelse return null) -| 1;
    var length = args.len;
    if (i < raw.len and raw[i] == ':') {
        const begin = i + 1;
        i = begin + digits(raw[begin..]);
        length = natural(raw[begin..i]) orelse return null;
    }
    if (i >= raw.len or raw[i] != '}') return null;
    return .{
        .value = if (start >= args.len) "" else try std.mem.join(arena, " ", args[start..@min(start +| length, args.len)]),
        .consumed = i + 1,
    };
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
        if (template[i] == '$' and i + 1 < template.len) {
            var end = i + 1;
            var value: ?[]const u8 = null;
            if (template[end] == '{') {
                if (!no_more_braces) {
                    if (try braced(tmp.allocator(), template[end + 1 ..], args, all, &no_more_braces)) |match| {
                        value = match.value;
                        end += 1 + match.consumed;
                    }
                }
            } else {
                end += targetLength(template[end..]);
                value = lookup(template[i + 1 .. end], args, all);
            }
            if (value) |v| {
                if (v.len > max - output.items.len) return error.PromptTooLarge;
                try output.appendSlice(gpa, v);
                i = end;
                continue;
            }
        }
        if (output.items.len >= max) return error.PromptTooLarge;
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

test "ECMAScript prompt separators outside quotes only" {
    const t = std.testing;
    var tmp = std.heap.ArenaAllocator.init(t.allocator);
    defer tmp.deinit();
    const a = tmp.allocator();
    const spaces = [_]u21{
        9,      10,     11,     12,     13,     32,     0xa0,   0x1680, 0x2000, 0x2001, 0x2002, 0x2003, 0x2004,
        0x2005, 0x2006, 0x2007, 0x2008, 0x2009, 0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff,
    };
    for (spaces) |cp| {
        var buf: [4]u8 = undefined;
        const sep = buf[0..try std.unicode.utf8Encode(cp, &buf)];
        const text = try std.mem.concat(a, u8, &.{ "λ", sep, "\"", sep, "\"", sep, "''" });
        const parsed = try parseCommandArgs(a, text);
        try t.expectEqual(3, parsed.len);
        try t.expectEqualStrings("λ", parsed[0]);
        try t.expectEqualStrings(sep, parsed[1]);
        try t.expectEqualStrings("", parsed[2]);
    }
    const literal = "a\u{85}b\u{180e}c\u{200b}d";
    const words = try parseCommandArgs(a, literal);
    try t.expectEqual(1, words.len);
    try t.expectEqualStrings(literal, words[0]);
}

test "invalid outer placeholders preserve valid inner references; inserted values stay literal" {
    const t = std.testing;
    const result = try substituteArgs(t.allocator, "${invalid:$1}|${@:1:$2}|${1:-$2}|${3:-$2}|${@:0:0}|${3:-$2", &.{ "$2", "z" });
    defer t.allocator.free(result);
    try t.expectEqualStrings("${invalid:$2}|${@:1:z}|$2|$2||${3:-z", result);
}

test "pinned Pi prompt argument and substitution assertions" {
    const t = std.testing;
    var tmp = std.heap.ArenaAllocator.init(t.allocator);
    defer tmp.deinit();
    const a = tmp.allocator();
    const Str = []const u8;
    const Pinned = struct {
        reference: Str,
        sha256LF: Str,
        license: Str,
        parse: []const struct { line: usize, input: Str, args: []const Str },
        substitute: []const struct { line: usize, template: Str, args: []const Str, output: Str },
    };
    const cases = try std.json.parseFromSliceLeaky(Pinned, a, @embedFile("prompt_cases.json"), .{});
    try t.expectEqual(29, cases.parse.len);
    try t.expectEqual(80, cases.substitute.len);
    for (cases.parse) |row| {
        errdefer std.debug.print("prompt-templates.test.ts:{d}\n", .{row.line});
        const parsed = try parseCommandArgs(a, row.input);
        try t.expectEqual(row.args.len, parsed.len);
        for (row.args, parsed) |expected, value| try t.expectEqualStrings(expected, value);
    }
    for (cases.substitute) |row| {
        errdefer std.debug.print("prompt-templates.test.ts:{d}\n", .{row.line});
        const result = try substituteArgs(t.allocator, row.template, row.args);
        defer t.allocator.free(result);
        try t.expectEqualStrings(row.output, result);
    }
}
