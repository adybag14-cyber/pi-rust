//! Compile search patterns once before walking. This dialect is deliberately
//! separate from permission selectors and .gitignore: expanding a search
//! feature must not change which tools a user has authorized or ignored files.
const std = @import("std");
const windows = @import("builtin").os.tag == .windows;
const Allocator = std.mem.Allocator;
const Error = error{ InvalidGlob, GlobTooComplex, OutOfMemory };
const BitSet = std.StaticBitSet(128);
const Class = struct { members: BitSet = .empty, inverse: bool = false };
const Atom = union(enum) { star, one, literal: u8, class: Class };
const Part = struct { recursive: bool = false, atoms: []const Atom = &.{} };

fn fold(c: u8, smart: bool) u8 {
    return if (smart) std.ascii.toLower(c) else c;
}

fn width(s: []const u8) usize {
    return @min(s.len, std.unicode.utf8ByteSequenceLength(s[0]) catch 1);
}

fn spend(budget: *usize) !void {
    if (budget.* == 0) return error.GlobWorkLimit;
    budget.* -= 1;
}

fn byte(s: []const u8, i: *usize) Error!u8 {
    if (i.* >= s.len) return error.InvalidGlob;
    if (!windows and s[i.*] == '\\') {
        i.* += 1;
        if (i.* >= s.len) return error.InvalidGlob;
    }
    defer i.* += 1;
    return s[i.*];
}

// Classes select ASCII bytes. Negation also accepts a non-ASCII scalar.
fn parseClass(s: []const u8, i: *usize, smart: bool) Error!Class {
    var cls = Class{};
    if (i.* < s.len and (s[i.*] == '!' or s[i.*] == '^')) {
        cls.inverse = true;
        i.* += 1;
    }
    while (true) {
        const lo = try byte(s, i);
        const range = i.* + 1 < s.len and s[i.*] == '-' and s[i.* + 1] != ']';
        if (range) i.* += 1;
        const hi = if (range) try byte(s, i) else lo;
        if (hi < lo or hi >= 128 or lo == '/' or hi == '/') return error.InvalidGlob;
        for (lo..@as(usize, hi) + 1) |c| cls.members.set(fold(@intCast(c), smart));
        if (i.* == s.len) return error.InvalidGlob;
        if (s[i.*] == ']') {
            i.* += 1;
            return cls;
        }
    }
}

fn compilePart(arena: Allocator, part: []const u8, smart: bool) Error!Part {
    if (std.mem.eql(u8, part, "**")) return .{ .recursive = true };
    const atoms = try arena.alloc(Atom, part.len);
    var used: usize = 0;
    var i: usize = 0;
    while (i < part.len) : (used += 1) {
        const c = part[i];
        i += 1;
        atoms[used] = switch (c) {
            '*' => .star,
            '?' => .one,
            '[' => .{ .class = try parseClass(part, &i, smart) },
            '\\' => if (!windows) .{ .literal = fold(try byteAfterEscape(part, &i), smart) } else return error.InvalidGlob,
            else => .{ .literal = fold(c, smart) },
        };
    }
    return .{ .atoms = atoms[0..used] };
}

fn byteAfterEscape(part: []const u8, i: *usize) Error!u8 {
    if (i.* == part.len) return error.InvalidGlob;
    defer i.* += 1;
    return part[i.*];
}

// A single retry cursor at each of the component and path levels. There is
// no recursive backtracking over stars. Charge visits across all alternatives
// and files so an expensive query cannot reset the work bound per entry.
fn component(atoms: []const Atom, name: []const u8, smart: bool, budget: *usize) !bool {
    var star: ?usize = null;
    var retry: usize = 0;
    var i: usize = 0;
    var p: usize = 0;
    while (p < name.len) {
        try spend(budget);
        if (i < atoms.len) {
            const b = fold(name[p], smart);
            const advance: usize = switch (atoms[i]) {
                .star => {
                    i += 1;
                    star = i;
                    retry = p;
                    continue;
                },
                .one => width(name[p..]),
                .literal => |v| @intFromBool(v == b),
                .class => |v| if ((b < 128 and v.members.isSet(b)) != v.inverse) width(name[p..]) else 0,
            };
            if (advance != 0) {
                p += advance;
                i += 1;
                continue;
            }
        }
        i = star orelse return false;
        retry += width(name[retry..]);
        p = retry;
    }
    while (i < atoms.len and atoms[i] == .star) i += 1;
    return i == atoms.len;
}

fn boundary(path: []const u8, start: usize) usize {
    return std.mem.indexOfScalarPos(u8, path, start, std.fs.path.sep) orelse path.len;
}

const Rule = struct {
    parts: []const Part,
    path_mode: bool,

    fn matches(rule: Rule, path: []const u8, smart: bool, budget: *usize) !bool {
        const text = if (rule.path_mode) path else std.fs.path.basename(path);
        var i: usize = 0;
        var p: usize = 0;
        var recursive: ?usize = null;
        var retry: usize = 0;
        while (p < text.len) {
            try spend(budget);
            if (i < rule.parts.len) {
                const part = rule.parts[i];
                if (part.recursive) {
                    i += 1;
                    if (i == rule.parts.len) return true;
                    recursive = i;
                    retry = p;
                    continue;
                }
                const end = boundary(text, p);
                if (try component(part.atoms, text[p..end], smart, budget)) {
                    i += 1;
                    p = @min(end + 1, text.len);
                    continue;
                }
            }
            i = recursive orelse return false;
            retry = @min(boundary(text, retry) + 1, text.len);
            p = retry;
        }
        // In particular "src/**" selects descendants, not "src" itself.
        return i == rule.parts.len;
    }
};

/// Matching primitives for Markdown skill discovery, not tool permissions.
/// One pattern, no search-specific braces, negation or smartcase. Caller
/// handles anchoring, directory rules, scope and a shared work limit.
pub const SkillPattern = struct {
    rule: Rule,

    pub fn init(arena: Allocator, text: []const u8, anchored: bool) !SkillPattern {
        if (text.len == 0 or text.len > 2048 or std.mem.indexOfScalar(u8, text, 0) != null) return error.InvalidGlob;
        const parts = try arena.alloc(Part, 1 + std.mem.countScalar(u8, text, '/'));
        var pieces = std.mem.splitScalar(u8, text, '/');
        for (parts) |*part| part.* = try compilePart(arena, pieces.next().?, false);
        return .{ .rule = .{ .parts = parts, .path_mode = anchored or parts.len > 1 } };
    }

    pub fn matches(self: SkillPattern, path: []const u8, budget: *usize) !bool {
        return self.rule.matches(path, false, budget);
    }
};

pub const Glob = struct {
    storage: std.heap.ArenaAllocator,
    rules: std.ArrayList(Rule) = .empty,
    smart: bool = false,
    negative: bool = false,
    absolute: bool = false,
    path_mode: bool = false,
    budget: usize = 128 * 1024 * 1024,

    pub fn init(gpa: Allocator, raw: []const u8, find: bool) !Glob {
        if (raw.len > 2048) return error.GlobTooComplex;
        if (std.mem.indexOfScalar(u8, raw, 0) != null) return error.InvalidGlob;
        var g: Glob = .{ .storage = .init(gpa), .smart = find };
        errdefer g.deinit();
        var text = try g.storage.allocator().dupe(u8, raw);
        if (!find and std.mem.startsWith(u8, text, "!")) {
            g.negative = true;
            text = text[1..];
        }
        for (text) |*c| {
            if (std.ascii.isUpper(c.*)) g.smart = false;
            if (windows and c.* == '\\') c.* = '/';
        }
        while (std.mem.startsWith(u8, text, "./")) text = text[2..];
        g.path_mode = std.mem.indexOfScalar(u8, text, '/') != null;
        g.absolute = find and std.fs.path.isAbsolute(text);
        if (!find and std.mem.startsWith(u8, text, "/")) text = text[1..];
        try g.expand(text, 0);
        return g;
    }

    pub fn deinit(self: *Glob) void {
        self.storage.deinit();
        self.* = undefined;
    }

    fn expand(self: *Glob, text: []const u8, depth: u8) Error!void {
        if (depth > 8 or self.rules.items.len >= 64) return error.GlobTooComplex;
        if (text.len == 0) return error.InvalidGlob;
        const a = self.storage.allocator();
        var start: usize = 0;
        var level: usize = 0;
        var commas: [63]usize = undefined;
        var n: usize = 0;
        var i: usize = 0;
        while (i < text.len) {
            const c = text[i];
            i += 1;
            switch (c) {
                '[' => _ = try parseClass(text, &i, self.smart),
                '\\' => _ = try byteAfterEscape(text, &i),
                '{' => {
                    if (level == 0) start = i - 1;
                    level += 1;
                    if (level > 8) return error.GlobTooComplex;
                },
                ',' => if (level == 1) {
                    if (n == commas.len) return error.GlobTooComplex;
                    commas[n] = i - 1;
                    n += 1;
                },
                '}' => {
                    if (level == 0) return error.InvalidGlob;
                    level -= 1;
                    if (level != 0) continue;
                    if (n == 0) return error.InvalidGlob;
                    var first = start + 1;
                    for (0..n + 1) |j| {
                        const end = if (j == n) i - 1 else commas[j];
                        if (end == first) return error.InvalidGlob;
                        const leaf = try std.mem.concat(a, u8, &.{ text[0..start], text[first..end], text[i..] });
                        try self.expand(leaf, depth + 1);
                        first = end + 1;
                    }
                    return;
                },
                else => {},
            }
        }
        if (level != 0) return error.InvalidGlob;
        const parts = try a.alloc(Part, 1 + std.mem.countScalar(u8, text, '/'));
        var pieces = std.mem.splitScalar(u8, text, '/');
        for (parts) |*part| part.* = try compilePart(a, pieces.next().?, self.smart);
        try self.rules.append(a, .{ .parts = parts, .path_mode = self.path_mode });
    }

    pub fn matches(self: *Glob, path: []const u8) !bool {
        for (self.rules.items) |rule| {
            if (try rule.matches(path, self.smart, &self.budget)) return !self.negative;
        }
        return self.negative;
    }
};

test "path rules select full components, not arbitrary prefixes" {
    const t = std.testing;
    const file = try std.fs.path.join(t.allocator, &.{ "src", "deep", "Étage.TS" });
    defer t.allocator.free(file);
    var g = try Glob.init(t.allocator, "././{src,tst}/**/?[t-u]age.{js,{ts,tsx}}", true);
    defer g.deinit();
    try t.expect(try g.matches(file));
    try t.expect(!try g.matches(std.fs.path.basename(file)));
    var desc = try Glob.init(t.allocator, "src/**", true);
    defer desc.deinit();
    try t.expect(!try desc.matches("src"));
    try t.expect(try desc.matches(file));
    var excl = try Glob.init(t.allocator, "!./[!0-9]*.{TS,tsx}", false);
    defer excl.deinit();
    try t.expect(!try excl.matches(file));
    try t.expect(try excl.matches("7.tsx"));
    try t.expect(try excl.matches("a.ts"));
}

test "path compilation and search work limits are per query" {
    const t = std.testing;
    for ([_][]const u8{ "foo[", "[z-a]", "x{a,b", "x{a,}", "!", "./" }) |bad|
        try t.expectError(error.InvalidGlob, Glob.init(t.allocator, bad, false));
    try t.expectError(error.GlobTooComplex, Glob.init(t.allocator, "{a,b}" ** 7, true));
    try t.expectError(error.GlobTooComplex, Glob.init(t.allocator, "a" ** 2049, true));
    var g = try Glob.init(t.allocator, "*aa", true);
    defer g.deinit();
    g.budget = 4;
    try t.expect(try g.matches("aa"));
    try t.expectError(error.GlobWorkLimit, g.matches("aa"));
}
