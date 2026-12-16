//! Interactive terminal color depth. This only reads environment hints;
//! it never probes the terminal, enables OSC sequences or launches a shell.
const std = @import("std");
const Env = std.process.Environ.Map;
const RGB = @import("colors.zig").RGB;
const eq = std.ascii.eqlIgnoreCase;
const begins = std.ascii.startsWithIgnoreCase;

pub fn enabled(env: *const Env, setting: ?bool) bool {
    return detect(env, setting, @import("builtin").os.tag == .windows);
}

fn detect(env: *const Env, setting: ?bool, windows: bool) bool {
    if (setting) |value| return value;
    const forced = env.get("PI_TRUE_COLOR") orelse "";
    if (std.mem.eql(u8, forced, "1")) return true;
    if (std.mem.eql(u8, forced, "0")) return false;

    const term = env.get("TERM") orelse "";
    const color = env.get("COLORTERM") orelse "";
    const direct = std.ascii.endsWithIgnoreCase(term, "-direct");
    const hint = direct or eq(color, "truecolor") or eq(color, "24bit");
    const program = env.get("TERM_PROGRAM") orelse "";
    // Outer terminal hints cannot certify that a multiplexer forwards RGB.
    if (begins(term, "tmux")) return hint;
    if (env.get("TMUX")) |mux| if (mux.len != 0) return hint;
    if (begins(term, "screen")) return direct;
    if (eq(program, "herdr")) return hint;
    if (hint or windows or begins(term, "alacritty")) return true;
    if (eq(program, "orca") and std.mem.eql(u8, env.get("ORCA_IMAGE_PROTOCOL") orelse "", "kitty")) return true;
    for (0..term.len) |i| if (begins(term[i..], "ghostty")) return true;
    if (eq(env.get("TERMINAL_EMULATOR") orelse "", "jetbrains-jediterm")) return true;
    for ([_][]const u8{ "rex", "kitty", "ghostty", "wezterm", "warpterminal", "iterm.app", "alacritty", "vscode", "zed" }) |name| {
        if (eq(program, name)) return true;
    }
    for ([_][]const u8{ "KITTY_WINDOW_ID", "GHOSTTY_RESOURCES_DIR", "WEZTERM_PANE", "WARP_SESSION_ID", "WARP_TERMINAL_SESSION_UUID", "ITERM_SESSION_ID", "WT_SESSION", "ALACRITTY_WINDOW_ID" }) |name| {
        if (env.get(name)) |value| if (value.len != 0) return true;
    }
    return false;
}

// Nearest xterm cube channel with ties going to the lower index.
fn channel(c: u8) u8 {
    if (c < 48) return 0;
    return @max(1, (c - 36) / 40);
}

fn distance(rgb: RGB, target: RGB) u32 {
    var sum: u32 = 0;
    for (rgb, target, [_]u32{ 299, 587, 114 }) |x, y, weight| {
        const difference: u32 = @max(x, y) - @min(x, y);
        sum += weight * difference * difference;
    }
    return sum;
}

/// Quantize like the pinned Pi TUI, allowing the gray ramp only for
/// near-neutral colors. The 240 generated indexes are all in [16,255].
pub fn paletteIndex(rgb: RGB) u8 {
    const r = channel(rgb[0]);
    const g = channel(rgb[1]);
    const b = channel(rgb[2]);
    const cube = 16 + 36 * r + 6 * g + b;
    if (@max(rgb[0], rgb[1], rgb[2]) - @min(rgb[0], rgb[1], rgb[2]) >= 10) return cube;
    const light = (299 * @as(u32, rgb[0]) + 587 * @as(u32, rgb[1]) + 114 * @as(u32, rgb[2]) + 500) / 1000;
    const offset: u8 = @intCast(@min(23, (light -| 4) / 10));
    const neutral = 8 + 10 * offset;
    const levels = [_]u8{ 0, 95, 135, 175, 215, 255 };
    if (distance(rgb, .{ neutral, neutral, neutral }) < distance(rgb, .{ levels[r], levels[g], levels[b] })) return 232 + offset;
    return cube;
}

test "terminal settings and explicit hints override conservative automatic capability" {
    const expect = std.testing.expect;
    var env = Env.init(std.testing.allocator);
    defer env.deinit();
    try expect(!detect(&env, null, false));
    try expect(detect(&env, null, true));
    try env.put("TERM_PROGRAM", "WezTerm");
    try expect(detect(&env, null, false));
    try env.put("TERM", "SCREEN-256color");
    try env.put("COLORTERM", "TRUECOLOR");
    try expect(!detect(&env, null, true));
    try env.put("PI_TRUE_COLOR", "1");
    try expect(detect(&env, null, false));
    try expect(!detect(&env, false, false));
    try env.put("TERM", "screen-direct");
    try env.put("PI_TRUE_COLOR", "0");
    try expect(!detect(&env, null, false));
    try expect(detect(&env, true, false));
    try env.put("PI_TRUE_COLOR", "auto");
    try expect(detect(&env, null, false));
    try env.put("TERM", "tmux");
    try env.put("COLORTERM", "");
    try expect(!detect(&env, null, true));
    try env.put("COLORTERM", "24Bit");
    try expect(detect(&env, null, false));
    try env.put("TERM", "xterm");
    try env.put("COLORTERM", "");
    try env.put("TMUX", "fixture");
    try expect(!detect(&env, null, false));
    try env.put("TMUX", "");
    try expect(detect(&env, null, false));
}

test "Pi indexed color fallback matches channel boundaries and the entire gray neighborhood" {
    const expect = std.testing.expectEqual;
    const levels = [_]u8{ 0, 95, 135, 175, 215, 255 };
    for (0..256) |i| {
        var nearest: usize = 0;
        var best: usize = 256;
        for (levels, 0..) |level, j| {
            const diff = @max(i, level) - @min(i, level);
            if (diff < best) {
                best = diff;
                nearest = j;
            }
        }
        try expect(nearest, @as(usize, channel(@intCast(i))));
    }
    // Independent reference over every color which can prefer the gray
    // ramp and its immediate edges, in ascending r/g/b order.
    var hash: u32 = 0x811c9dc5;
    var samples: usize = 0;
    for (0..256) |r| {
        const lo = r -| 10;
        const hi = @min(r + 11, 256);
        for (lo..hi) |g| {
            for (lo..hi) |b| {
                const index = paletteIndex(.{ @intCast(r), @intCast(g), @intCast(b) });
                hash = (hash ^ index) *% 16777619;
                samples += 1;
            }
        }
    }
    try expect(@as(usize, 109046), samples);
    try expect(@as(u32, 0xd3ac84ac), hash);
    try expect(@as(u8, 23), paletteIndex(.{ 18, 52, 86 }));
    try expect(@as(u8, 146), paletteIndex(.{ 170, 187, 204 }));
    try expect(@as(u8, 202), paletteIndex(.{ 255, 85, 0 }));
}
