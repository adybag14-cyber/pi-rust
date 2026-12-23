//! Pi prompt templates, shell-style positional parameters and legacy {{var}} expansion.
const std = @import("std");
const Io = std.Io;
const markdown = @import("markdown.zig");
const Allocator = std.mem.Allocator;
const configured = @import("configured_files.zig");
const MemberGate = configured.MemberGate;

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
    try scanFilteredDir(gpa, io, dir_path, out, null);
}

pub fn scanFilteredDir(gpa: Allocator, io: Io, dir_path: []const u8, out: *std.ArrayList(PromptTemplate), gate: ?MemberGate) !void {
    const dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.SymLinkLoop => return,
        else => return err,
    };
    defer dir.close(io);
    try scanOpenedFiltered(gpa, io, dir, dir_path, out, gate);
}

/// Scan only the caller-admitted, already open directory.
pub fn scanOpenedDir(gpa: Allocator, io: Io, dir: Io.Dir, dir_path: []const u8, out: *std.ArrayList(PromptTemplate)) !void {
    var it = dir.iterate();
    try scanOpenedEntries(gpa, io, dir, dir_path, out, null, &it, readExplicitScannedPrompt);
}

const max_scanned_templates = 512;

fn readScannedPrompt(gpa: Allocator, io: Io, dir: Io.Dir, name: []const u8) !?[]u8 {
    return configured.readOrdinaryChild(gpa, io, dir, name, 512 * 1024, true) catch |err| switch (err) {
        error.ExpectedOrdinaryResourceLeaf => null,
        else => return err,
    };
}

fn readExplicitScannedPrompt(gpa: Allocator, io: Io, dir: Io.Dir, name: []const u8) !?[]u8 {
    if (std.mem.eql(u8, name, ".md")) return readScannedPrompt(gpa, io, dir, name);
    return configured.PromptLeaf.readExplicitDirectoryMember(gpa, io, dir, name) catch |err| switch (err) {
        error.ExpectedOrdinaryResourceLeaf => null,
        else => return err,
    };
}

fn scanOpenedFiltered(gpa: Allocator, io: Io, dir: Io.Dir, dir_path: []const u8, out: *std.ArrayList(PromptTemplate), gate: ?MemberGate) !void {
    var it = dir.iterate();
    try scanOpenedEntries(gpa, io, dir, dir_path, out, gate, &it, readScannedPrompt);
}

fn scanOpenedEntries(
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    dir_path: []const u8,
    out: *std.ArrayList(PromptTemplate),
    gate: ?MemberGate,
    it: anytype,
    comptime readChild: anytype,
) !void {
    const conventional = if (gate) |filter| filter.conventional_prompts else null;
    var prepared = false;
    var denied_slots: usize = 0;
    var saw_stemless = false;
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".md")) continue;
        const full = try std.fs.path.join(gpa, &.{ dir_path, entry.name });
        defer gpa.free(full);
        if (gate) |filter| if (!filter.allows(full)) continue;
        if (std.mem.eql(u8, entry.name, ".md")) {
            saw_stemless = true;
            continue;
        }
        if (out.items.len >= max_scanned_templates - denied_slots) return error.TooManyTemplates;
        if (conventional) |policy| {
            if (!prepared) {
                try policy.prepareFn(policy.context);
                prepared = true;
            }
            if (!policy.allowsFn(policy.context, entry.name)) {
                // A denied ordinary name still uses a slot, without a leaf probe.
                denied_slots += 1;
                continue;
            }
        }
        const content = (try readChild(gpa, io, dir, entry.name)) orelse continue;
        errdefer gpa.free(content);
        try out.ensureUnusedCapacity(gpa, 1);
        const item = try templateFromBytes(gpa, full, content);
        out.appendAssumeCapacity(item);
    }

    // A bare .md can validate below capacity, but cannot take a name slot.
    // Decide after named entries so a full scan never probes this leaf.
    if (saw_stemless and out.items.len < max_scanned_templates - denied_slots) {
        const content = (try readChild(gpa, io, dir, ".md")) orelse return;
        defer gpa.free(content);
        if (!std.unicode.utf8ValidateSlice(content)) return error.InvalidMarkdown;
    }
}

pub fn loadFile(gpa: Allocator, io: Io, path: []const u8) !PromptTemplate {
    if (!std.mem.endsWith(u8, path, ".md")) return error.ExpectedMarkdown;
    const content = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(512 * 1024));
    errdefer gpa.free(content);
    return templateFromBytes(gpa, path, content);
}

/// The caller already holds and has admitted this directory.
pub fn loadOrdinaryChild(gpa: Allocator, io: Io, directory: Io.Dir, path: []const u8) !PromptTemplate {
    const content = (try @import("configured_files.zig").readOrdinaryChild(gpa, io, directory, std.fs.path.basename(path), 512 * 1024, false)).?;
    errdefer gpa.free(content);
    return templateFromBytes(gpa, path, content);
}

fn templateFromBytes(gpa: Allocator, path: []const u8, content: []const u8) !PromptTemplate {
    return configured.PromptLeaf.fromOwnedBytes(PromptTemplate, gpa, path, content);
}

pub fn loadConfigured(gpa: Allocator, io: Io, base: []const u8) ![]PromptTemplate {
    return takeConfiguredFiles(gpa, try configured.load(gpa, io, base, .prompt, std.math.maxInt(usize)));
}

pub fn loadConfiguredFromSettings(gpa: Allocator, scope: *const configured.ScopeSettings) ![]PromptTemplate {
    return takeConfiguredFiles(gpa, try scope.files(gpa, .prompt, std.math.maxInt(usize)));
}

fn takeConfiguredFiles(gpa: Allocator, files: []configured.File) ![]PromptTemplate {
    errdefer configured.deinit(gpa, files);
    const out = try gpa.alloc(PromptTemplate, files.len);
    var count: usize = 0;
    errdefer {
        for (out[0..count]) |item| gpa.free(item.name);
        gpa.free(out);
    }
    for (files, out) |file, *item| {
        if (!std.unicode.utf8ValidateSlice(file.bytes)) return error.InvalidMarkdown;
        item.* = .{
            .name = try gpa.dupe(u8, std.fs.path.stem(file.path)),
            .path = file.path,
            .content = file.bytes,
        };
        count += 1;
    }
    gpa.free(files); // The ordinary file data now belongs to the templates.
    return out;
}

const spaceWidth = @import("../agent/command_space.zig").width;

pub fn nameLength(raw: []const u8) usize {
    for (0..raw.len) |i| if (spaceWidth(raw[i..]) != 0) return i;
    return raw.len;
}

const PlainArgStorage = enum { owned, borrowed };

/// Quotes start only at token boundaries; inside them only the matching quote
/// may be escaped. An unclosed quote is a literal, not an instruction to a shell.
/// The returned argument bytes do not borrow from the caller.
pub fn parseCommandArgs(arena: Allocator, raw: []const u8) ![]const []const u8 {
    return parseCommandArgsWithStorage(arena, raw, .owned);
}

fn parseCommandArgsWithStorage(arena: Allocator, raw: []const u8, storage: PlainArgStorage) ![]const []const u8 {
    var tokens: std.ArrayList([]const u8) = .empty;
    var pos: usize = 0;
    while (pos < raw.len) {
        const skipped = spaceWidth(raw[pos..]);
        if (skipped != 0) {
            pos += skipped;
            continue;
        }
        const quote = raw[pos];
        const quoted = quote == '\'' or quote == '"';
        if (storage == .borrowed and !quoted) {
            const start = pos;
            while (pos < raw.len and spaceWidth(raw[pos..]) == 0) : (pos += 1) {}
            try tokens.append(arena, raw[start..pos]);
            continue;
        }
        var token: std.ArrayList(u8) = .empty;
        if (quoted) {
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

const ArgumentValue = union(enum) {
    bytes: []const u8,
    joined: []const []const u8,

    fn isEmpty(self: ArgumentValue) bool {
        return switch (self) {
            .bytes => |bytes| bytes.len == 0,
            .joined => |parts| parts.len == 0 or (parts.len == 1 and parts[0].len == 0),
        };
    }

    fn appendBounded(self: ArgumentValue, gpa: Allocator, out: *std.ArrayList(u8), remaining: usize) !void {
        switch (self) {
            .bytes => |bytes| {
                if (bytes.len > remaining) return error.PromptTooLarge;
                try out.appendSlice(gpa, bytes);
            },
            .joined => |parts| {
                // Count space separators and borrowed bytes before reserving
                // destination space. Subtract to avoid overflow.
                const separators = parts.len -| 1;
                if (separators > remaining) return error.PromptTooLarge;
                var left = remaining - separators;
                for (parts) |part| {
                    if (part.len > left) return error.PromptTooLarge;
                    left -= part.len;
                }
                try out.ensureUnusedCapacity(gpa, remaining - left);
                for (parts, 0..) |part, index| {
                    if (index != 0) out.appendAssumeCapacity(' ');
                    try out.appendSlice(gpa, part);
                }
            },
        }
    }
};

fn lookup(target: []const u8, args: []const []const u8) ?ArgumentValue {
    if (std.mem.eql(u8, target, "@") or std.mem.eql(u8, target, "ARGUMENTS")) return .{ .joined = args };
    const n = natural(target) orelse return null;
    return .{ .bytes = if (n == 0 or n > args.len) "" else args[n - 1] };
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

const Replacement = struct { value: ArgumentValue, consumed: usize };

/// Match only a valid prefix following `${`. A malformed brace does not
/// swallow later tokens. Search for a closing brace only after matching a
/// valid default prefix; a failed search covers the rest of the template.
fn braced(raw: []const u8, args: []const []const u8, exhausted: *bool) ?Replacement {
    const key = targetLength(raw);
    if (key == 0) return null;
    if (std.mem.startsWith(u8, raw[key..], ":-")) {
        const end = std.mem.indexOfScalarPos(u8, raw, key + 2, '}') orelse {
            exhausted.* = true;
            return null;
        };
        const value = lookup(raw[0..key], args) orelse unreachable;
        return .{ .value = if (value.isEmpty()) .{ .bytes = raw[key + 2 .. end] } else value, .consumed = end + 1 };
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
        .value = if (start >= args.len) .{ .bytes = "" } else .{ .joined = args[start..@min(start +| length, args.len)] },
        .consumed = i + 1,
    };
}

/// Single pass: argument text containing other placeholders is never expanded.
/// Bound the expanded prompt to avoid accidental quadratic memory growth.
pub fn substituteArgs(gpa: Allocator, template: []const u8, args: []const []const u8) ![]u8 {
    const max = 2 * 1024 * 1024;
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(gpa);
    var no_more_braces = false;
    var i: usize = 0;
    while (i < template.len) {
        if (template[i] == '$' and i + 1 < template.len) {
            var end = i + 1;
            var value: ?ArgumentValue = null;
            if (template[end] == '{') {
                if (!no_more_braces) {
                    if (braced(template[end + 1 ..], args, &no_more_braces)) |match| {
                        value = match.value;
                        end += 1 + match.consumed;
                    }
                }
            } else {
                end += targetLength(template[end..]);
                value = lookup(template[i + 1 .. end], args);
            }
            if (value) |v| {
                try v.appendBounded(gpa, &output, max - output.items.len);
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
    const body = (try markdown.parsePrompt(a, template.content)).body;
    const legacy = try expand(a, body, &.{ "cwd", "model", "provider" }, &.{ cwd, model, provider });
    // Legacy values can introduce dollar references, so check only after
    // expansion. Borrowed arguments last through the owning substitution.
    if (std.mem.indexOfScalar(u8, legacy, '$') == null) return substituteArgs(gpa, legacy, &.{});
    return substituteArgs(gpa, legacy, try parseCommandArgsWithStorage(a, raw, .borrowed));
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

test "ordinary prompt directories do not publish paths as stemless Markdown names" {
    const t = std.testing;
    const gpa = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];

    try tmp.dir.createDirPath(io, ".pi/prompts");
    try tmp.dir.writeFile(io, .{ .sub_path = ".pi/prompts/.md", .data = "stemless body stays unnamed" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".pi/prompts/.hidden.md", .data = "named hidden body" });

    const templates = try discover(gpa, io, root, null);
    defer {
        for (templates) |*item| item.deinit(gpa);
        gpa.free(templates);
    }
    try t.expectEqual(@as(usize, 1), templates.len);
    try t.expectEqualStrings(".hidden", templates[0].name);
    try t.expectEqualStrings("named hidden body", templates[0].content);
    const hidden = try std.fs.path.join(gpa, &.{ root, ".pi", "prompts", ".hidden.md" });
    defer gpa.free(hidden);
    try t.expectEqualStrings(hidden, templates[0].path);

    try tmp.dir.writeFile(io, .{ .sub_path = ".pi/prompts/.md", .data = "\xff" });
    try t.expectError(error.InvalidMarkdown, discover(gpa, io, root, null));
}

test "bare prompt validation is deferred behind named capacity in either directory order" {
    const t = std.testing;
    const a = t.allocator;
    const Cursor = struct {
        const Entry = struct { name: []const u8, kind: Io.File.Kind = .file };
        names: []const []const u8,
        position: usize = 0,

        fn next(self: *@This(), _: Io) !?Entry {
            if (self.position == self.names.len) return null;
            const entry: Entry = .{ .name = self.names[self.position] };
            self.position += 1;
            return entry;
        }
    };
    const Probe = struct {
        threadlocal var calls: [3][]const u8 = .{ "", "", "" };
        threadlocal var count: usize = 0;
        threadlocal var bad_stemless: bool = false;

        fn begin(bad: bool) void {
            calls = .{ "", "", "" };
            count = 0;
            bad_stemless = bad;
        }

        fn allowNamed(_: *const anyopaque, full: []const u8) bool {
            return !std.mem.eql(u8, std.fs.path.basename(full), ".md");
        }

        fn read(gpa: Allocator, _: Io, _: Io.Dir, name: []const u8) !?[]u8 {
            if (count == calls.len) return error.UnexpectedFixtureRead;
            calls[count] = name;
            count += 1;
            const body = if (std.mem.eql(u8, name, "keep.md"))
                "kept named prompt"
            else if (std.mem.eql(u8, name, ".hidden.md"))
                "kept hidden prompt"
            else if (std.mem.eql(u8, name, ".md"))
                (if (bad_stemless) "\xff" else "validated but unnamed")
            else
                return error.UnexpectedFixtureRead;
            return try gpa.dupe(u8, body);
        }
    };
    defer Probe.begin(false);
    const Scenario = enum { full_after_named, valid_below, malformed_below, denied_below, named_overflow };
    const orders = [_][3][]const u8{
        .{ ".md", "keep.md", ".hidden.md" },
        .{ "keep.md", ".hidden.md", ".md" },
    };
    for (orders) |order| {
        for ([_]Scenario{ .full_after_named, .valid_below, .malformed_below, .denied_below, .named_overflow }) |scenario| {
            const filled: usize = switch (scenario) {
                .full_after_named => 510,
                .valid_below, .malformed_below, .denied_below => 509,
                .named_overflow => 511,
            };
            var out: std.ArrayList(PromptTemplate) = .empty;
            defer out.deinit(a);
            // Stand in for already admitted entries; only this scan's new
            // items own allocations that must be released here.
            for (0..filled) |_| try out.append(a, .{ .name = "earlier", .path = "", .content = "" });
            defer {
                for (out.items[filled..]) |*item| item.deinit(a);
            }
            var cursor: Cursor = .{ .names = &order };
            Probe.begin(scenario != .valid_below);
            const gate: ?MemberGate = if (scenario == .denied_below)
                .{ .context = &order, .allowsFn = Probe.allowNamed }
            else
                null;

            // No platform directory order or real file is involved. The
            // private scan loop sees the same fictional records both ways.
            const result = scanOpenedEntries(a, t.io, Io.Dir.cwd(), "fictional", &out, gate, &cursor, Probe.read);
            switch (scenario) {
                .malformed_below => try t.expectError(error.InvalidMarkdown, result),
                .named_overflow => try t.expectError(error.TooManyTemplates, result),
                else => try result,
            }
            const emitted: usize = if (scenario == .named_overflow) 1 else 2;
            try t.expectEqual(filled + emitted, out.items.len);
            try t.expectEqualStrings("keep.md", Probe.calls[0]);
            try t.expectEqualStrings("kept named prompt", out.items[filled].content);
            if (scenario == .named_overflow) {
                try t.expectEqual(@as(usize, 1), Probe.count);
                try t.expectEqual(@as(usize, max_scanned_templates), out.items.len);
                continue;
            }
            try t.expectEqualStrings(".hidden.md", Probe.calls[1]);
            try t.expectEqualStrings(".hidden", out.items[filled + 1].name);
            try t.expectEqualStrings("kept hidden prompt", out.items[filled + 1].content);
            if (scenario == .full_after_named or scenario == .denied_below) {
                try t.expectEqual(@as(usize, 2), Probe.count);
            } else {
                try t.expectEqual(@as(usize, 3), Probe.count);
                try t.expectEqualStrings(".md", Probe.calls[2]);
            }
        }
    }
}

test "conventional prompt exclusions consume capacity without reading the denied name" {
    const t = std.testing;
    const a = t.allocator;
    const Cursor = struct {
        const Entry = struct { name: []const u8, kind: Io.File.Kind = .file };
        names: []const []const u8,
        position: usize = 0,

        fn next(self: *@This(), _: Io) !?Entry {
            if (self.position == self.names.len) return null;
            const entry: Entry = .{ .name = self.names[self.position] };
            self.position += 1;
            return entry;
        }
    };
    const ReaderProbe = struct {
        preparations: usize = 0,
        threadlocal var named_reads: usize = 0;
        threadlocal var stemless_reads: usize = 0;

        fn prepare(hook: *anyopaque) anyerror!void {
            const probe: *@This() = @ptrCast(@alignCast(hook));
            probe.preparations += 1;
            if (probe.preparations != 1) return error.UnexpectedFixturePrepare;
        }

        fn allows(_: *const anyopaque, leaf: []const u8) bool {
            return !std.mem.eql(u8, leaf, "drop.md");
        }

        fn read(gpa: Allocator, _: Io, _: Io.Dir, name: []const u8) !?[]u8 {
            if (std.mem.eql(u8, name, ".md")) {
                stemless_reads += 1;
                return try gpa.dupe(u8, "\xff");
            }
            if (!std.mem.eql(u8, name, ".hidden.md")) return error.UnexpectedFixtureRead;
            named_reads += 1;
            return try gpa.dupe(u8, "kept named prompt");
        }

        fn reset() void {
            named_reads = 0;
            stemless_reads = 0;
        }
    };
    defer ReaderProbe.reset();
    const orders = [_][3][]const u8{
        .{ ".md", "drop.md", ".hidden.md" },
        .{ ".hidden.md", "drop.md", ".md" },
    };
    for (orders, 0..) |order, i| {
        for (509..512) |filled| {
            var out: std.ArrayList(PromptTemplate) = .empty;
            defer out.deinit(a);
            for (0..filled) |_| try out.append(a, .{ .name = "earlier", .path = "", .content = "" });
            defer {
                for (out.items[filled..]) |*item| item.deinit(a);
            }
            var probe = ReaderProbe{};
            ReaderProbe.reset();
            const policy: MemberGate.ConventionalPrompts = .{ .context = &probe, .prepareFn = ReaderProbe.prepare, .allowsFn = ReaderProbe.allows };
            var cursor: Cursor = .{ .names = &order };
            const result = scanOpenedEntries(a, t.io, Io.Dir.cwd(), "fictional", &out, policy.attach(null), &cursor, ReaderProbe.read);
            switch (filled) {
                509 => try t.expectError(error.InvalidMarkdown, result),
                510 => try result,
                511 => try t.expectError(error.TooManyTemplates, result),
                else => unreachable,
            }
            const emitted: usize = if (filled == 511 and i == 0) 0 else 1;
            try t.expectEqual(@as(usize, 1), probe.preparations);
            try t.expectEqual(filled + emitted, out.items.len);
            try t.expectEqual(emitted, ReaderProbe.named_reads);
            try t.expectEqual(@as(usize, if (filled == 509) 1 else 0), ReaderProbe.stemless_reads);
            if (emitted != 0) {
                try t.expectEqualStrings(".hidden", out.items[filled].name);
                try t.expectEqualStrings("kept named prompt", out.items[filled].content);
            }
        }
    }

    var empty: std.ArrayList(PromptTemplate) = .empty;
    defer empty.deinit(a);
    var stemless: Cursor = .{ .names = &.{".md"} };
    var probe = ReaderProbe{};
    ReaderProbe.reset();
    const policy: MemberGate.ConventionalPrompts = .{ .context = &probe, .prepareFn = ReaderProbe.prepare, .allowsFn = ReaderProbe.allows };
    try t.expectError(error.InvalidMarkdown, scanOpenedEntries(a, t.io, Io.Dir.cwd(), "fictional", &empty, policy.attach(null), &stemless, ReaderProbe.read));
    try t.expectEqual(@as(usize, 0), probe.preparations);
    try t.expectEqual(@as(usize, 1), ReaderProbe.stemless_reads);
}

test "held explicit prompt directories admit the exact named file byte limit" {
    const resources = @import("resources.zig");
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    const limit = 512 * 1024;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();

    const bytes = try a.alloc(u8, limit + 1);
    defer a.free(bytes);
    @memset(bytes, 'x');
    try tmp.dir.createDirPath(io, "explicit");
    try tmp.dir.writeFile(io, .{ .sub_path = "explicit/named.md", .data = bytes[0..limit] });
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const root = try std.fs.path.join(a, &.{ cwd, "explicit" });
    defer a.free(root);
    const opts: resources.Options = .{
        .no_context_files = true,
        .no_skills = true,
        .no_prompt_templates = true,
        .template_args = &.{"./explicit"},
        .system_prompt = "Fictional system input.",
        .no_default_append_system_prompt = true,
    };

    var selected = try resources.Snapshot.load(a, io, cwd, null, opts);
    defer selected.deinit();
    try t.expectEqual(@as(usize, 1), selected.commands.len);
    try t.expectEqual(@as(usize, 1), selected.templates.len);
    try t.expectEqualStrings("named", selected.commands[0].name);
    try t.expectEqualStrings("temporary", selected.commands[0].sourceInfo.scope);
    try t.expectEqual(@as(usize, limit), selected.templates[0].content.len);
    try t.expect(std.mem.eql(u8, bytes[0..limit], selected.templates[0].content));

    var shared: std.ArrayList(PromptTemplate) = .empty;
    defer {
        for (shared.items) |*item| item.deinit(a);
        shared.deinit(a);
    }
    try t.expectError(error.StreamTooLong, scanDir(a, io, root, &shared));
    try t.expectEqual(@as(usize, 0), shared.items.len);

    try tmp.dir.writeFile(io, .{ .sub_path = "explicit/named.md", .data = bytes });
    try t.expectError(error.ConfiguredResourceTooLarge, resources.Snapshot.load(a, io, cwd, null, opts));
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

test "joined prompt arguments respect the remaining budget before allocation" {
    const t = std.testing;
    const limit = 2 * 1024 * 1024;
    const payload = try t.allocator.alloc(u8, limit - 1);
    defer t.allocator.free(payload);
    @memset(payload, 'x');

    const too_long = [_][]const u8{ "a", payload };
    var refused = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    const blocked = refused.allocator();
    try t.expectError(error.PromptTooLarge, substituteArgs(blocked, "${@:1:2}", &too_long));
    try t.expectError(error.PromptTooLarge, substituteArgs(blocked, "$ARGUMENTS", &too_long));
    try t.expect(!refused.has_induced_failure);
    try t.expectEqual(@as(usize, 0), refused.alloc_index);

    const fitting = [_][]const u8{ "a", payload[0 .. payload.len - 1], "unselected" };
    var after_prefix = t.FailingAllocator.init(t.allocator, .{ .fail_index = 1 });
    try t.expectError(error.PromptTooLarge, substituteArgs(after_prefix.allocator(), "p${@:1:2}", &fitting));
    try t.expect(!after_prefix.has_induced_failure);
    const exact = try substituteArgs(t.allocator, "${@:1:2}", &fitting);
    defer t.allocator.free(exact);
    try t.expectEqual(@as(usize, limit), exact.len);
    try t.expectEqualStrings("a ", exact[0..2]);
    try t.expect(std.mem.eql(u8, fitting[1], exact[2..]));

    var scratch: [1024]u8 = undefined;
    var small = std.heap.FixedBufferAllocator.init(&scratch);
    const small_allocator = small.allocator();
    const used = try substituteArgs(small_allocator, "$1", &.{ "kept", payload });
    defer small_allocator.free(used);
    try t.expectEqualStrings("kept", used);

    for ([_]struct { parts: []const []const u8, expected: []const u8 }{
        .{ .parts = &.{}, .expected = "fallback" },
        .{ .parts = &.{""}, .expected = "fallback" },
        .{ .parts = &.{ "", "" }, .expected = " " },
    }) |example| {
        const result = try substituteArgs(t.allocator, "${ARGUMENTS:-fallback}", example.parts);
        defer t.allocator.free(result);
        try t.expectEqualStrings(example.expected, result);
    }
}

test "prompt invocation borrows unused plain arguments and still owns its result" {
    const t = std.testing;
    const raw = try t.allocator.alloc(u8, 32 * 1024);
    defer t.allocator.free(raw);
    @memset(raw, 'x');
    @memcpy(raw[0..5], "tiny ");
    const leading: PromptTemplate = .{ .name = "fixture", .path = "fixture.md", .content = "$1" };

    // Reproduce the old invocation up to the owned-token allocation: even
    // after its small legacy expansion this cap cannot hold the plain tail.
    {
        var backing: [4096]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&backing);
        var scratch = std.heap.ArenaAllocator.init(fixed.allocator());
        defer scratch.deinit();
        const a = scratch.allocator();
        const old = try expand(a, markdown.parse(leading.content).body, &.{ "cwd", "model", "provider" }, &.{ "", "", "" });
        try t.expectEqualStrings("$1", old);
        try t.expectError(error.OutOfMemory, parseCommandArgs(a, raw));
    }
    {
        var backing: [4096]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&backing);
        const a = fixed.allocator();
        const result = try invoke(a, leading, raw, "", "", "");
        defer a.free(result);
        @memcpy(raw[0..4], "evil");
        try t.expectEqualStrings("tiny", result);
    }

    // A long quoted value cannot use the plain borrowing path. A static
    // body can still build its owning output without looking at that value.
    raw[0] = '"';
    raw[raw.len - 1] = '"';
    {
        var backing: [4096]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&backing);
        const a = fixed.allocator();
        var static_template = leading;
        static_template.content = "Static {{provider}}";
        const result = try invoke(a, static_template, raw, "", "", "fictional");
        defer a.free(result);
        try t.expectEqualStrings("Static fictional", result);
    }

    var template = leading;
    template.content = "{{cwd}}|{{model}}|{{provider}}|$2|${3:-none}|$4|${@:5}";
    const mixed = try invoke(
        t.allocator,
        template,
        "α\u{00a0}\"say \\\"hi\\\"\"tail\u{2003}''\u{2028}doesn't\u{3000}'unclosed word",
        "$1",
        "fixture-model",
        "fixture-provider",
    );
    defer t.allocator.free(mixed);
    try t.expectEqualStrings("α|fixture-model|fixture-provider|say \"hi\"tail|none|doesn't|'unclosed word", mixed);
    template.content = "{{cwd}}";
    const legacy_only = try invoke(t.allocator, template, "used", "$1", "", "");
    defer t.allocator.free(legacy_only);
    try t.expectEqualStrings("used", legacy_only);

    var public_input = [_]u8{ 'c', 'o', 'p', 'y' };
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const owned = try parseCommandArgs(scratch.allocator(), &public_input);
    public_input[0] = 's';
    try t.expectEqualStrings("copy", owned[0]);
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
