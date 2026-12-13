//! Small, bounded non-backtracking matcher for line-oriented source searches.
//! UTF-8 exact text is supported; classes, dot and case folding are byte/ASCII.
const std = @import("std");
const Allocator = std.mem.Allocator;
const charset = std.StaticBitSet(256);
const max_states = 1536;
const Bits = std.StaticBitSet(max_states);
const State = struct {
    kind: enum { byte, split, jump, start, end, boundary, accept },
    next: usize = 0,
    alt: usize = 0,
    chars: charset = .empty,
};
const Range = struct { start: usize, end: usize };

const CompileError = error{ OutOfMemory, PatternTooComplex, InvalidPattern, UnsupportedPattern };
const Compiler = struct {
    gpa: Allocator,
    input: []const u8,
    cursor: usize = 0,
    fold: bool,
    states: std.ArrayList(State) = .empty,

    fn emit(self: *Compiler, state: State) CompileError!usize {
        if (self.states.items.len >= max_states) return error.PatternTooComplex;
        try self.states.append(self.gpa, state);
        return self.states.items.len - 1;
    }

    fn eat(self: *Compiler, ch: u8) bool {
        if (self.cursor == self.input.len or self.input[self.cursor] != ch) return false;
        self.cursor += 1;
        return true;
    }

    fn take(self: *Compiler) CompileError!u8 {
        if (self.cursor == self.input.len) return error.InvalidPattern;
        defer self.cursor += 1;
        return self.input[self.cursor];
    }

    fn expression(self: *Compiler, depth: u8) CompileError!Range {
        if (depth > 20) return error.PatternTooComplex;
        var left = try self.sequence(depth);
        while (self.eat('|')) {
            const right = try self.sequence(depth);
            const first = try self.emit(.{ .kind = .split, .next = left.start, .alt = right.start });
            const last = try self.emit(.{ .kind = .jump });
            self.states.items[left.end].next = last;
            self.states.items[right.end].next = last;
            left = .{ .start = first, .end = last };
        }
        return left;
    }

    fn sequence(self: *Compiler, depth: u8) CompileError!Range {
        var result: ?Range = null;
        while (self.cursor < self.input.len) {
            const ch = self.input[self.cursor];
            if (ch == '|' or ch == ')') break;
            var part = try self.atom(depth);
            if (self.cursor < self.input.len) {
                const quantifier = self.input[self.cursor];
                if (quantifier == '*' or quantifier == '+' or quantifier == '?') {
                    self.cursor += 1;
                    const exit = try self.emit(.{ .kind = .jump });
                    const repeat = try self.emit(.{ .kind = .split, .next = part.start, .alt = exit });
                    self.states.items[part.end].next = if (quantifier == '?') exit else repeat;
                    part = .{ .start = if (quantifier == '+') part.start else repeat, .end = exit };
                }
            }
            if (result) |r| {
                self.states.items[r.end].next = part.start;
                result.?.end = part.end;
            } else result = part;
        }
        return result orelse error.InvalidPattern;
    }

    fn atom(self: *Compiler, depth: u8) CompileError!Range {
        const ch = try self.take();
        var state: State = .{ .kind = .byte };
        switch (ch) {
            '(' => {
                const sub = try self.expression(depth + 1);
                if (!self.eat(')')) return error.InvalidPattern;
                return sub;
            },
            '^' => state.kind = .start,
            '$' => state.kind = .end,
            '.' => state.chars = .full,
            '[' => {
                const inverse = self.eat('^');
                var any = false;
                while (!self.eat(']')) {
                    any = true;
                    var first = try self.take();
                    if (first == '\\') {
                        first = try self.take();
                        if (self.escaped(first, &state.chars)) continue;
                    }
                    var last = first;
                    if (self.cursor + 1 < self.input.len and self.input[self.cursor + 1] != ']' and self.eat('-')) {
                        last = try self.take();
                        if (last == '\\') last = try self.take();
                        if (last < first) return error.InvalidPattern;
                    }
                    for (first..@as(usize, last) + 1) |b| self.set(&state.chars, @intCast(b));
                }
                if (!any) return error.InvalidPattern;
                if (inverse) state.chars.toggleAll();
            },
            '\\' => {
                const escaped_ch = try self.take();
                if (escaped_ch == 'b') {
                    state.kind = .boundary;
                } else if (!self.escaped(escaped_ch, &state.chars)) {
                    if (std.ascii.isAlphanumeric(escaped_ch)) return error.UnsupportedPattern;
                    self.set(&state.chars, escaped_ch);
                }
            },
            '*', '+', '?' => return error.InvalidPattern,
            '{', '}' => return error.UnsupportedPattern,
            else => self.set(&state.chars, ch),
        }
        const i = try self.emit(state);
        const end = try self.emit(.{ .kind = .jump });
        self.states.items[i].next = end;
        return .{ .start = i, .end = end };
    }

    fn set(self: *Compiler, chars: *charset, byte: u8) void {
        chars.set(byte);
        if (self.fold) {
            chars.set(std.ascii.toLower(byte));
            chars.set(std.ascii.toUpper(byte));
        }
    }

    fn escaped(self: *Compiler, marker: u8, chars: *charset) bool {
        switch (marker) {
            't' => self.set(chars, '\t'),
            'n' => self.set(chars, '\n'),
            'r' => self.set(chars, '\r'),
            'd', 'D', 's', 'S', 'w', 'W' => {
                for (0..256) |i| {
                    const b: u8 = @intCast(i);
                    const matches = switch (std.ascii.toLower(marker)) {
                        'd' => std.ascii.isDigit(b),
                        's' => std.ascii.isWhitespace(b),
                        'w' => word(b),
                        else => unreachable,
                    };
                    if (matches != std.ascii.isUpper(marker)) chars.set(i);
                }
            },
            else => return false,
        }
        return true;
    }
};

fn word(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_';
}

pub const Matcher = struct {
    gpa: Allocator,
    states: []State,
    entry: usize = 0,
    literal: ?[]const u8 = null,
    fold: bool,

    pub fn init(gpa: Allocator, input: []const u8, literal: bool, ignore_case: bool) !Matcher {
        if (input.len == 0) return error.EmptyPattern;
        if (literal or std.mem.indexOfAny(u8, input, ".^$[](){}|*+?\\") == null) {
            return .{ .gpa = gpa, .states = &.{}, .literal = input, .fold = ignore_case };
        }
        if (input.len > 512) return error.PatternTooComplex;
        var p = Compiler{ .gpa = gpa, .input = input, .fold = ignore_case };
        errdefer p.states.deinit(gpa);
        const compiled = try p.expression(0);
        if (p.cursor != input.len) return error.InvalidPattern;
        p.states.items[compiled.end].kind = .accept;
        return .{ .gpa = gpa, .states = try p.states.toOwnedSlice(gpa), .entry = compiled.start, .fold = ignore_case };
    }

    pub fn deinit(self: *Matcher) void {
        self.gpa.free(self.states);
    }

    pub fn matches(self: Matcher, line: []const u8) bool {
        if (self.literal) |text| {
            if (!self.fold) return std.mem.indexOf(u8, line, text) != null;
            return std.ascii.indexOfIgnoreCase(line, text) != null;
        }
        var pending: Bits = .empty;
        for (0..line.len + 1) |pos| {
            // Epsilon closure: process a state at most once per input byte.
            pending.set(self.entry);
            var visited: Bits = .empty;
            var next: Bits = .empty;
            while (pending.findFirstSet()) |i| {
                pending.unset(i);
                if (visited.isSet(i)) continue;
                visited.set(i);
                const s = self.states[i];
                switch (s.kind) {
                    .accept => return true,
                    .byte => if (pos < line.len and s.chars.isSet(line[pos])) {
                        next.set(s.next);
                    },
                    .jump => pending.set(s.next),
                    .split => {
                        pending.set(s.next);
                        pending.set(s.alt);
                    },
                    .start => if (pos == 0) {
                        pending.set(s.next);
                    },
                    .end => if (pos == line.len) {
                        pending.set(s.next);
                    },
                    .boundary => if ((pos > 0 and word(line[pos - 1])) != (pos < line.len and word(line[pos]))) {
                        pending.set(s.next);
                    },
                }
            }
            pending = next;
        }
        return false;
    }
};

fn separator(c: u8) bool {
    return c == '/' or c == '\\';
}

/// Path-component wildcard matching with a single retry point, not recursive
/// exponential backtracking. '**' is handled by the outer component matcher.
fn segment(glob: []const u8, text: []const u8) bool {
    var gi: usize = 0;
    var ti: usize = 0;
    var star: ?usize = null;
    var retry: usize = 0;
    while (ti < text.len) {
        if (gi < glob.len and glob[gi] == '*') {
            gi += 1;
            star = gi;
            retry = ti;
        } else if (gi < glob.len and (glob[gi] == '?' or glob[gi] == text[ti])) {
            gi += 1;
            ti += 1;
        } else if (star) |after| {
            retry += 1;
            ti = retry;
            gi = after;
        } else return false;
    }
    while (gi < glob.len and glob[gi] == '*') gi += 1;
    return gi == glob.len;
}

fn stop(path: []const u8, start: usize) usize {
    var i = start;
    while (i < path.len and !separator(path[i])) i += 1;
    return i;
}

pub fn globMatch(glob: []const u8, path: []const u8) bool {
    if (std.mem.indexOfAny(u8, glob, "/\\") == null) {
        if (std.mem.eql(u8, glob, "**")) return true;
        return std.mem.indexOfAny(u8, path, "/\\") == null and segment(glob, path);
    }
    var gi: usize = 0;
    var pi: usize = 0;
    var recursive: ?usize = null;
    var retry: usize = 0;
    while (pi < path.len) {
        const g_end = stop(glob, gi);
        const p_end = stop(path, pi);
        const part = glob[gi..g_end];
        if (std.mem.eql(u8, part, "**")) {
            if (g_end == glob.len) return true;
            gi = g_end + 1;
            recursive = gi;
            retry = pi;
        } else if (gi < glob.len and segment(part, path[pi..p_end])) {
            gi = @min(g_end + 1, glob.len);
            pi = @min(p_end + 1, path.len);
        } else if (recursive) |after| {
            const end = stop(path, retry);
            if (end == path.len) return false;
            retry = end + 1;
            gi = after;
            pi = retry;
        } else return false;
    }
    while (gi < glob.len) {
        const end = stop(glob, gi);
        if (!std.mem.eql(u8, glob[gi..end], "**")) return false;
        gi = @min(end + 1, glob.len);
    }
    return true;
}

test "bounded search patterns: anchors, groups, repetitions, classes and escapes" {
    const gpa = std.testing.allocator;
    var m = try Matcher.init(gpa, "^(pub\\s+)?(fn|const)\\s+[A-Z_]\\w*\\b", false, true);
    defer m.deinit();
    try std.testing.expect(m.matches("pub fn load_1()"));
    try std.testing.expect(m.matches("const VALUE: u8"));
    try std.testing.expect(!m.matches("   fn t()"));
    try std.testing.expect(!m.matches("pub fn 9"));
    var repeated = try Matcher.init(gpa, "(a+)+b$", false, false);
    defer repeated.deinit();
    try std.testing.expect(!repeated.matches("a" ** 200));
    try std.testing.expect(repeated.matches("aaaab"));
    var escaped = try Matcher.init(gpa, "foo\\.\\d+[^a-z]$", false, false);
    defer escaped.deinit();
    try std.testing.expect(escaped.matches("foo.12!"));
    try std.testing.expect(!escaped.matches("foo.12x"));
    try std.testing.expectError(error.InvalidPattern, Matcher.init(gpa, "[z-a]", false, false));
    try std.testing.expectError(error.UnsupportedPattern, Matcher.init(gpa, "x{3}", false, false));
}

test "glob stars never cross a path separator except a complete recursive segment" {
    try std.testing.expect(!globMatch("sub/*", "sub/nested/item"));
    try std.testing.expect(globMatch("sub/**/file.?ig", "sub\\file.zig"));
    try std.testing.expect(globMatch("**/*.txt", "a.txt"));
    try std.testing.expect(globMatch("**/*.txt", "a/b/c.txt"));
    try std.testing.expect(!globMatch("**/test", "prefix-test"));
    try std.testing.expect(globMatch("r*d", "read"));
}
