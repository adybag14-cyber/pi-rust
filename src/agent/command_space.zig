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
    return switch (std.unicode.utf8Decode(raw[0..n]) catch return 0) {
        0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => n,
        else => 0,
    };
}
