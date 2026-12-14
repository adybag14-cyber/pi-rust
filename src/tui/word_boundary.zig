//! Unicode 17 default word boundaries (UAX #29 revision 47).
//! https://www.unicode.org/reports/tr29/tr29-47.html#Word_Boundary_Rules
//! Positions are byte offsets in validated UTF-8. Never normalizes input.
const std = @import("std");
const grapheme = @import("grapheme.zig");
const table = @import("word_boundary_data.zig").transitions;

// Values also used by tools/native/ucd.zig.
pub const Kind = enum(u5) {
    other,
    cr,
    lf,
    newline,
    extend,
    zwj,
    regional_indicator,
    format,
    katakana,
    hebrew_letter,
    aletter,
    single_quote,
    double_quote,
    midnumlet,
    midletter,
    midnum,
    numeric,
    extendnumlet,
    wsegspace,

    fn ignored(self: Kind) bool {
        return self == .extend or self == .format or self == .zwj;
    }

    fn hardBreak(self: Kind) bool {
        return self == .cr or self == .lf or self == .newline;
    }

    fn letter(self: Kind) bool {
        return self == .aletter or self == .hebrew_letter;
    }

    fn midLetter(self: Kind) bool {
        return self == .midletter or self == .midnumlet or self == .single_quote;
    }

    fn midNumber(self: Kind) bool {
        return self == .midnum or self == .midnumlet or self == .single_quote;
    }

    pub fn wordLike(self: Kind) bool {
        return self.letter() or self == .numeric or self == .katakana;
    }
};

pub fn property(cp: u21) Kind {
    var lo: usize = 0;
    var hi: usize = table.len;
    while (lo + 1 < hi) {
        const mid = lo + (hi - lo) / 2;
        if (table[mid] >> 5 <= cp) lo = mid else hi = mid;
    }
    return @enumFromInt(@as(u5, @truncate(table[lo])));
}

pub const Profile = enum { unicode_default, editor };
pub const Scalar = struct { code: u21, end: usize, kind: Kind };

pub fn scalarAt(text: []const u8, at: usize, profile: Profile) Scalar {
    const width = std.unicode.utf8ByteSequenceLength(text[at]) catch unreachable;
    const end = at + width;
    const code = std.unicode.utf8Decode(text[at..end]) catch unreachable;
    const kind: Kind = if (profile == .editor and (code == ':' or code == 0xff1a)) .other else property(code);
    return .{ .code = code, .end = end, .kind = kind };
}

/// Allocation-free boundary scan. RI parity follows significant scalars.
pub const Iterator = struct {
    text: []const u8,
    profile: Profile = .unicode_default,
    offset: usize = 0,
    started: bool = false,
    finished: bool = false,
    raw: Kind = .other,
    prev: Kind = .other,
    prev2: Kind = .other,
    odd_ri: bool = false,

    fn accept(self: *Iterator, right: Scalar) void {
        self.offset = right.end;
        self.raw = right.kind;
        if (right.kind.ignored()) return;
        self.prev2 = self.prev;
        self.prev = right.kind;
        self.odd_ri = right.kind == .regional_indicator and !self.odd_ri;
    }

    fn following(self: *const Iterator, end: usize) Kind {
        var at = end;
        while (at < self.text.len) {
            const tail = scalarAt(self.text, at, self.profile);
            if (!tail.kind.ignored()) return tail.kind;
            at = tail.end;
        }
        return .other;
    }

    fn separates(self: *const Iterator, right: Scalar) bool {
        const b = right.kind;
        const a = self.prev;
        const a2 = self.prev2;
        // WB3-4 see the raw neighbor.
        if (self.raw == .cr and b == .lf) return false;
        if (self.raw.hardBreak() or b.hardBreak()) return true;
        if (self.raw == .zwj and grapheme.isPictographic(right.code)) return false;
        if (self.raw == .wsegspace and b == .wsegspace) return false;
        if (b.ignored()) return false;
        // WB5-13b see significant neighbors; a bridge may look ahead.
        if (a.letter() and b.letter()) return false;
        if (a.letter() and b.midLetter() and self.following(right.end).letter()) return false;
        if (a2.letter() and a.midLetter() and b.letter()) return false;
        if (a == .hebrew_letter and b == .single_quote) return false;
        if (a == .hebrew_letter and b == .double_quote and self.following(right.end) == .hebrew_letter) return false;
        if (a2 == .hebrew_letter and a == .double_quote and b == .hebrew_letter) return false;
        if (a == .numeric and (b == .numeric or b.letter())) return false;
        if (a.letter() and b == .numeric) return false;
        if (a2 == .numeric and a.midNumber() and b == .numeric) return false;
        if (a == .numeric and b.midNumber() and self.following(right.end) == .numeric) return false;
        if (a == .katakana and b == .katakana) return false;
        if ((a.wordLike() or a == .extendnumlet) and b == .extendnumlet) return false;
        if (a == .extendnumlet and b.wordLike()) return false;
        if (a == .regional_indicator and b == .regional_indicator and self.odd_ri) return false;
        return true;
    }

    /// Start and end each appear once; empty text yields exactly zero.
    pub fn next(self: *Iterator) ?usize {
        if (!self.started) {
            self.started = true;
            if (self.text.len == 0) self.finished = true else self.accept(scalarAt(self.text, 0, self.profile));
            return 0;
        }
        while (self.offset < self.text.len) {
            const at = self.offset;
            const right = scalarAt(self.text, at, self.profile);
            const cut = self.separates(right);
            self.accept(right);
            if (cut) return at;
        }
        if (self.finished) return null;
        self.finished = true;
        return self.text.len;
    }
};

test "all published 1,944 Unicode 17 default word cases" {
    const t = std.testing;
    var fixture = std.mem.tokenizeAny(u8, @embedFile("word_boundary_cases.txt"), "\r\n");
    var count: usize = 0;
    while (fixture.next()) |line| {
        var text: [128]u8 = undefined;
        var offsets: [32]usize = undefined;
        var size: usize = 0;
        var n: usize = 0;
        var groups = std.mem.tokenizeScalar(u8, line, ' ');
        while (groups.next()) |group| {
            if (n + 1 >= offsets.len) return error.WordFixtureTooLarge;
            offsets[n] = size;
            n += 1;
            var values = std.mem.tokenizeScalar(u8, group, '-');
            while (values.next()) |raw| {
                if (size + 4 > text.len) return error.WordFixtureTooLarge;
                size += try std.unicode.utf8Encode(try std.fmt.parseInt(u21, raw, 16), text[size..]);
            }
        }
        offsets[n] = size;
        var actual = Iterator{ .text = text[0..size] };
        errdefer std.debug.print("WordBreakTest case {d}: {s}\n", .{ count + 1, line });
        for (offsets[0 .. n + 1]) |want| try t.expectEqual(@as(?usize, want), actual.next());
        try t.expectEqual(@as(?usize, null), actual.next());
        count += 1;
    }
    try t.expectEqual(@as(usize, 1944), count);
    var empty = Iterator{ .text = "" };
    try t.expectEqual(@as(?usize, 0), empty.next());
    try t.expectEqual(@as(?usize, null), empty.next());
}
