const std = @import("std");

/// ECMAScript whitespace and line terminators used by Pi's prompt grammar.
/// This is not Unicode White_Space: include BOM, exclude U+0085. Do not
/// use this to grant actions. It is shared with the conservative prompt filter.
pub fn width(raw: []const u8) usize {
    if (raw.len == 0) return 0;
    switch (raw[0]) {
        9...13, ' ' => return 1,
        0xc2, 0xe1, 0xe2, 0xe3, 0xef => {},
        else => return 0,
    }
    const n = std.unicode.utf8ByteSequenceLength(raw[0]) catch return 0;
    if (raw.len < n) return 0;
    return if (isSpace(std.unicode.utf8Decode(raw[0..n]) catch return 0)) n else 0;
}

pub fn isSpace(cp: u21) bool {
    return switch (cp) {
        9...13, ' ', 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => true,
        else => false,
    };
}

/// ECMAScript trim for titles, visible assistant text and query boundaries.
/// Borrow the original UTF-8 and keep all interior whitespace unchanged.
pub fn trim(input: []const u8) []const u8 {
    var value = input;
    while (value.len != 0) {
        const n = width(value);
        if (n == 0) break;
        value = value[n..];
    }
    while (value.len != 0) {
        var i = value.len - 1;
        while (i != 0 and (value[i] & 0xc0) == 0x80) i -= 1;
        if (width(value[i..]) != value.len - i) break;
        value = value[0..i];
    }
    return value;
}

test "trim preserves NEL, interior whitespace, invalid tails and non-ASCII text" {
    const t = std.testing;
    const boundary = "\t\n\x0b\x0c\r \u{a0}\u{1680}\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}\u{2007}\u{2008}\u{2009}\u{200a}\u{2028}\u{2029}\u{202f}\u{205f}\u{3000}\u{feff}";
    const inner = "hello\u{202f} λ\u{85}";
    try t.expectEqualStrings(inner, trim(boundary ++ inner ++ boundary));
    try t.expectEqualStrings("", trim(boundary));
    try t.expectEqualStrings("\xc2\xa0\x80", trim(" x\xc2\xa0\x80 ")[1..]);
    try t.expectEqualStrings("\u{85}", trim("\u{85}"));
}
