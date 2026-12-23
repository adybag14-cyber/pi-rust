// Adapted for Zig from packages/tui/src/oklab.ts at earendil-works/pi db59616,
// itself derived from https://bottosson.github.io/posts/colorpicker/.
// MIT License
//
// Copyright (c) 2021 Björn Ottosson
// Copyright (c) 2026 Earendil Inc.
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

//! Parse inert theme colors into RGB. Only numeric channels may reach the
//! terminal renderer; escape sequences from theme files never do.
const std = @import("std");
const Vec = [3]f64;
pub const RGB = [3]u8;
const rows = [3]Vec{
    .{ 4.0767416360759583, -3.3077115392580629, 0.2309699031821043 },
    .{ -1.2684379732850315, 2.6097573492876882, -0.341319376002657 },
    .{ -0.0041960761386756, -0.7034186179359362, 1.7076146940746117 },
};
fn dot(row: Vec, x: Vec) f64 {
    return row[0] * x[0] + row[1] * x[1] + row[2] * x[2];
}

const Sample = struct {
    cube: Vec,
    first: Vec,
    second: Vec,

    fn at(slopes: Vec, l: f64, c: f64) Sample {
        var out: Sample = undefined;
        for (slopes, 0..) |k, i| {
            const v = l + c * k;
            out.cube[i] = v * v * v;
            out.first[i] = 3 * k * v * v;
            out.second[i] = 6 * k * k * v;
        }
        return out;
    }

    // Halley's method against one channel's gamut boundary.
    fn delta(self: Sample, weights: Vec, target: f64) f64 {
        const f = dot(weights, self.cube) - target;
        const f1 = dot(weights, self.first);
        const f2 = dot(weights, self.second);
        const u = f1 / (f1 * f1 - 0.5 * f * f2);
        if (target == 1 and u < 0) return std.math.inf(f64);
        return -f * u;
    }

    fn inSrgbGamut(self: Sample) bool {
        const epsilon: f64 = 1e-7;
        for (rows) |row| {
            const channel = dot(row, self.cube);
            if (!(channel >= -epsilon and channel <= 1.0 + epsilon)) return false;
        }
        return true;
    }

    fn rgb(self: Sample) RGB {
        var out: RGB = undefined;
        for (rows, 0..) |row, i| {
            const x = dot(row, self.cube);
            const v = if (x <= 0.0031308) 12.92 * x else 1.055 * std.math.pow(f64, x, 1.0 / 2.4) - 0.055;
            out[i] = @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
        }
        return out;
    }
};

fn mappedOklch(slopes: Vec, lightness: f64, requested_chroma: f64) Sample {
    const direct = Sample.at(slopes, lightness, requested_chroma);
    if (direct.inSrgbGamut()) return direct;

    var best = Sample.at(slopes, lightness, 0);
    var low: f64 = 0;
    var high = requested_chroma;
    for (0..20) |_| {
        const middle = (low + high) / 2;
        const candidate = Sample.at(slopes, lightness, middle);
        if (candidate.inSrgbGamut()) {
            best = candidate;
            low = middle;
        } else {
            high = middle;
        }
    }
    return best;
}

fn sq(x: f64) f64 {
    return x * x;
}

fn chroma(l: f64, a: f64, b: f64, slopes: Vec, s: f64) f64 {
    if (s == 0 or l < 1e-10 or l > 1 - 1e-10) return 0;
    const channel: usize = if (-1.8817031 * a - 0.80936501 * b > 1) 0 else if (1.8144408 * a - 1.19445267 * b > 1) 1 else 2;
    const poly = [3][5]f64{
        .{ 1.19086277, 1.76576728, 0.59662641, 0.75515197, 0.56771245 },
        .{ 0.73956515, -0.45954404, 0.08285427, 0.12541073, -0.14503204 },
        .{ 1.35733652, -0.00915799, -1.1513021, -0.50559606, 0.00692167 },
    };
    const k = poly[channel];
    const fit = k[0] + k[1] * a + k[2] * b + k[3] * a * a + k[4] * a * b;
    const sat = fit + Sample.at(slopes, 1, fit).delta(rows[channel], 0);
    const peak = Sample.at(slopes, 1, sat).cube;
    const peak_l = std.math.cbrt(1 / @max(dot(rows[0], peak), dot(rows[1], peak), dot(rows[2], peak)));
    const line = @min(l * sat, (1 - l) * peak_l * sat / (1 - peak_l));
    var max_c = line;
    if (l > peak_l) {
        const edge = Sample.at(slopes, l, line);
        max_c += @min(edge.delta(rows[0], 1), edge.delta(rows[1], 1), edge.delta(rows[2], 1));
    }
    const mid_s = 0.11516993 + 1 / (7.4477897 + 4.1590124 * b + a * (-2.19557347 + 1.75198401 * b +
        a * (-2.13704948 - 10.02301043 * b + a * (-4.24894561 + 5.38770819 * b + 4.69891013 * a))));
    const mid_t = 0.11239642 + 1 / (1.6132032 - 0.68124379 * b + a * (0.40370612 + 0.90148123 * b +
        a * (-0.27087943 + 0.6122399 * b + a * (0.00299215 - 0.45399568 * b - 0.14661872 * a))));
    const mid = 0.9 * (max_c / line) * @sqrt(@sqrt(1 / (1 / sq(sq(l * mid_s)) + 1 / sq(sq((1 - l) * mid_t)))));
    const start = @sqrt(1 / (1 / sq(l * 0.4) + 1 / sq((1 - l) * 0.8)));
    const lower = s < 0.8;
    const t = if (lower) 1.25 * s else 5 * (s - 0.8);
    const gain = if (lower) 0.8 * start else 0.3125 * sq(mid) / start;
    const span = if (lower) mid else max_c - mid;
    const base = if (lower) 0 else mid;
    return base + (t * gain) / (1 - (1 - gain / span) * t);
}

fn number(text: []const u8) !f64 {
    if (text.len == 0 or text.len > 48) return error.InvalidColor;
    for (text) |ch| switch (ch) {
        '0'...'9', '+', '-', '.', 'e', 'E' => {},
        else => return error.InvalidColor,
    };
    const x = std.fmt.parseFloat(f64, text) catch return error.InvalidColor;
    if (!std.math.isFinite(x)) return error.InvalidColor;
    return x;
}
fn fraction(text: []const u8) !f64 {
    const x = if (std.mem.endsWith(u8, text, "%")) (try number(text[0 .. text.len - 1])) / 100 else try number(text);
    if (x < 0 or x > 1) return error.InvalidColor;
    return x;
}
fn angle(text: []const u8) !f64 {
    const h = try number(if (std.ascii.endsWithIgnoreCase(text, "deg")) text[0 .. text.len - 3] else text);
    return @mod(h, 360.0) * (std.math.pi / 180.0);
}

pub fn parse(text: []const u8) !RGB {
    if (text.len > 0 and text[0] == '#') {
        if (text.len != 4 and text.len != 7) return error.InvalidColor;
        var out: RGB = undefined;
        for (&out, 0..) |*v, i| {
            const u = if (text.len == 4) i + 1 else 2 * i + 1;
            const hi = std.fmt.charToDigit(text[u], 16) catch return error.InvalidColor;
            const lo = if (text.len == 4) hi else std.fmt.charToDigit(text[u + 1], 16) catch return error.InvalidColor;
            v.* = (hi << 4) | lo;
        }
        return out;
    }
    const hsl = std.ascii.startsWithIgnoreCase(text, "okhsl(");
    if ((!hsl and !std.ascii.startsWithIgnoreCase(text, "oklch(")) or text[text.len - 1] != ')') return error.InvalidColor;
    var parts = std.mem.tokenizeAny(u8, text[6 .. text.len - 1], " \t\r\n");
    const x = parts.next() orelse return error.InvalidColor;
    const y = parts.next() orelse return error.InvalidColor;
    const z = parts.next() orelse return error.InvalidColor;
    if (parts.next() != null) return error.InvalidColor;
    const radians = try angle(if (hsl) x else z);
    const a = @cos(radians);
    const b = @sin(radians);
    const slopes: Vec = .{ 0.3963377773761749 * a + 0.2158037573099136 * b, -0.1055613458156586 * a - 0.0638541728258133 * b, -0.0894841775298119 * a - 1.2914855480194092 * b };
    var l = try fraction(if (hsl) z else x);
    if (hsl) l = (l * l + 0.206 * l) / ((1.206 / 1.03) * (l + 0.03));
    const c = if (hsl) chroma(l, a, b, slopes, try fraction(y)) else try number(y);
    if (c < 0 or c > 4 or !std.math.isFinite(c)) return error.InvalidColor;
    if (hsl) return Sample.at(slopes, l, c).rgb();
    return mappedOklch(slopes, l, c).rgb();
}

test "Pi OKHSL red cusp, grayscale endpoints, wrapped hue and RGB shorthands" {
    try std.testing.expectEqual(RGB{ 255, 0, 0 }, try parse("okhsl(29.23 100% 56.8%)"));
    try std.testing.expectEqual(RGB{ 255, 255, 255 }, try parse("okhsl(29.23 1 100%)"));
    try std.testing.expectEqual(RGB{ 0, 0, 0 }, try parse("oklch(0 0 25deg)"));
    try std.testing.expectEqual(try parse("OKHSL(-65deg .5 .67)"), try parse("okhsl(295 50% 67%)"));
    try std.testing.expectEqual(RGB{ 255, 17, 170 }, try parse("#f1A"));
    try std.testing.expectEqual(RGB{ 18, 52, 86 }, try parse("#123456"));
}
test "reject malformed colors, infinities and terminal controls" {
    for ([_][]const u8{ "", "#abc1", "#1+3", "#12345z", "okhsl(10 120% .2)", "okhsl(0 0 inf)", "oklch(.3 1e999 0)", "oklch(1 0 0 extra)", "\x1b[2J" }) |v| {
        try std.testing.expectError(error.InvalidColor, parse(v));
    }
}
