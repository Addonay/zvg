//! Port of resvg/crates/svgtypes/src/color.rs.

const std = @import("std");
const Error = @import("error.zig").Error;
const Stream = @import("stream.zig").Stream;
const colors = @import("colors.zig");
const angle = @import("angle.zig");
const number = @import("number.zig");

/// Longest name that `parseColor` lowercases into a stack buffer.
/// The longest CSS named color has 20 letters, so a longer ident is never a color.
const max_name_len = 32;

/// Representation of the [`<color>`] type.
///
/// [`<color>`]: https://www.w3.org/TR/css-color-3/
pub const Color = struct {
    red: u8,
    green: u8,
    blue: u8,
    alpha: u8,

    /// Constructs a new `Color` from RGB values.
    pub fn initRgb(red: u8, green: u8, blue: u8) Color {
        return .{ .red = red, .green = green, .blue = blue, .alpha = 255 };
    }

    /// Constructs a new `Color` from RGB values in the range 0..1.
    fn initRgbF32(rgb: [3]f32) Color {
        const red = std.math.lossyCast(u8, @round(rgb[0] * 255.0));
        const green = std.math.lossyCast(u8, @round(rgb[1] * 255.0));
        const blue = std.math.lossyCast(u8, @round(rgb[2] * 255.0));
        return initRgb(red, green, blue);
    }

    /// Constructs a new `Color` from RGBA values.
    pub fn initRgba(red: u8, green: u8, blue: u8, alpha: u8) Color {
        return .{ .red = red, .green = green, .blue = blue, .alpha = alpha };
    }

    /// A `Color` set to black.
    pub const black: Color = initRgb(0, 0, 0);

    /// A `Color` set to white.
    pub const white: Color = initRgb(255, 255, 255);

    pub fn fromStr(text: []const u8) Error!Color {
        return Stream.parseAll(Color, text, Stream.parseColor);
    }
};

/// Tries to parse a color, but doesn't advance on error.
pub fn tryParseColor(self: *Stream) ?Color {
    var s = self.*;
    if (s.parseColor()) |color| {
        self.* = s;
        return color;
    } else |_| {
        return null;
    }
}

/// Parses a color.
pub fn parseColor(self: *Stream) Error!Color {
    if (self.eat("#")) return parseHexColor(self);

    const raw = self.consumeAsciiIdent();
    if (raw.len > max_name_len) return error.InvalidValue;
    var buf: [max_name_len]u8 = undefined;
    const name = std.ascii.lowerString(buf[0..raw.len], raw);

    if (std.mem.eql(u8, name, "transparent")) return Color.initRgba(0, 0, 0, 0);

    if (!self.eat("(")) return colors.fromName(name) orelse error.InvalidValue;

    var color: Color = if (std.mem.eql(u8, name, "rgb") or std.mem.eql(u8, name, "rgba"))
        try parseRgb(self)
    else if (std.mem.eql(u8, name, "hsl") or std.mem.eql(u8, name, "hsla"))
        try parseHsl(self)
    else if (std.mem.eql(u8, name, "hwb"))
        try parseHwb(self)
    else
        return error.InvalidValue;

    self.skipSpaces();

    // Only `hwb()` requires the slash, because it has no syntax with commas.
    if (self.eat("/") or (!std.mem.eql(u8, name, "hwb") and self.peek() != ')')) {
        color.alpha = std.math.lossyCast(u8, @round((try self.parseNumberOrPercent()) * 255.0));
        self.skipSpaces();
    }

    try self.expect(")");
    return color;
}

/// <https://www.w3.org/TR/css-color-4/#hex-notation>
fn parseHexColor(self: *Stream) Error!Color {
    const hex = self.takeWhile(isHexDigit);

    switch (hex.len) {
        3 => return Color.initRgb(short(hex, 0), short(hex, 1), short(hex, 2)),
        4 => return Color.initRgba(short(hex, 0), short(hex, 1), short(hex, 2), short(hex, 3)),
        6 => return Color.initRgb(long(hex, 0), long(hex, 1), long(hex, 2)),
        8 => return Color.initRgba(long(hex, 0), long(hex, 1), long(hex, 2), long(hex, 3)),
        else => return error.InvalidValue,
    }
}

fn isHexDigit(c: u8) bool {
    return (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
}

/// The value of a hex digit, which the caller has checked with `isHexDigit`.
fn hexDigit(c: u8) u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => 0,
    };
}

fn short(hex: []const u8, i: usize) u8 {
    return hexDigit(hex[i]) * 17;
}

fn long(hex: []const u8, i: usize) u8 {
    return hexDigit(hex[2 * i]) * 16 + hexDigit(hex[2 * i + 1]);
}

fn parseRgb(self: *Stream) Error!Color {
    var rgb = [3]u8{ 0, 0, 0 };
    var percentages: usize = 0;
    var commas: usize = 0;
    for (&rgb) |*component| {
        var value = try number.parseNumber(self);
        if (self.eat("%")) {
            value = value / 100.0 * 255.0;
            percentages += 1;
        }
        component.* = std.math.lossyCast(u8, @round(value));
        self.skipSpaces();
        if (self.eat(",")) commas += 1;
    }

    // Only the syntax without commas allows mixing numbers and percentages.
    if (commas > 0 and !(percentages == 0 or percentages == 3)) return error.InvalidValue;

    return Color.initRgb(rgb[0], rgb[1], rgb[2]);
}

fn parseHsl(self: *Stream) Error!Color {
    const hue = try parseHue(self);
    self.skipSeparator();
    const saturation: f32 = @floatCast(clampF64((try self.parseNumberOrPercent()), 0.0, 1.0));
    self.skipSeparator();
    const lightness: f32 = @floatCast(clampF64((try self.parseNumberOrPercent()), 0.0, 1.0));
    self.skipSeparator();
    return Color.initRgbF32(hslToRgb(hue, saturation, lightness));
}

/// <https://www.w3.org/TR/css-color-4/#hwb-to-rgb>
fn parseHwb(self: *Stream) Error!Color {
    const hue = try parseHue(self);
    const white = try parseHwbComponent(self);
    const black = try parseHwbComponent(self);

    if (white + black >= 1.0) {
        const gray = white / (white + black);
        return Color.initRgbF32(.{ gray, gray, gray });
    }

    const factor = 1.0 - white - black;
    var rgb = hslToRgb(hue, 1.0, 0.5);
    for (&rgb) |*c| c.* = c.* * factor + white;
    return Color.initRgbF32(rgb);
}

/// Parses an angle and maps it to the range 0..6.
fn parseHue(self: *Stream) Error!f32 {
    const degrees = (try angle.parseAngle(self)).toDegrees();
    const wrapped = @rem(@rem(degrees, 360.0) + 360.0, 360.0);
    return @as(f32, @floatCast(wrapped)) / 60.0;
}

fn parseHwbComponent(self: *Stream) Error!f32 {
    const n = try number.parseNumber(self);
    _ = self.eat("%");
    return @floatCast(clampF64(n / 100.0, 0.0, 1.0));
}

/// Same as Rust's `f64::clamp`: NaN stays NaN.
fn clampF64(x: f64, lo: f64, hi: f64) f64 {
    var v = x;
    if (v < lo) v = lo;
    if (v > hi) v = hi;
    return v;
}

// `hue` is in a 0..6 range, while `saturation` and `lightness` are in a 0..1 range.
// Based on https://www.w3.org/TR/css-color-3/#hsl-color
fn hslToRgb(hue: f32, saturation: f32, lightness: f32) [3]f32 {
    const t2: f32 = if (lightness <= 0.5)
        lightness * (saturation + 1.0)
    else
        lightness + saturation - (lightness * saturation);
    const t1 = lightness * 2.0 - t2;

    const hues = [3]f32{ hue + 2.0, hue, hue + 4.0 };
    var out: [3]f32 = undefined;
    for (hues, 0..) |h, i| {
        const m = @rem(h, 6.0);
        out[i] = if (m < 1.0)
            (t2 - t1) * m + t1
        else if (m < 3.0)
            t2
        else if (m < 4.0)
            (t2 - t1) * (4.0 - m) + t1
        else
            t1;
    }
    return out;
}

test "color parsing" {
    const ok = [_]struct { []const u8, Color }{
        .{ "#ff0000", Color.initRgb(255, 0, 0) },
        .{ "#FF0000", Color.initRgb(255, 0, 0) },
        .{ "#f00", Color.initRgb(255, 0, 0) },
        .{ "#ff0000ff", Color.initRgba(255, 0, 0, 255) },
        .{ "#FF0000FF", Color.initRgba(255, 0, 0, 255) },
        .{ "#f00f", Color.initRgba(255, 0, 0, 255) },
        .{ "  #ff0000  ", Color.initRgb(255, 0, 0) },
        .{ "rgb(254, 203, 231)", Color.initRgb(254, 203, 231) },
        .{ " rgb( 77 , 77 , 77 ) ", Color.initRgb(77, 77, 77) },
        .{ "rgb(50%, 50%, 50%)", Color.initRgb(128, 128, 128) },
        .{ "rgb(140%, -10%, 130%)", Color.initRgb(255, 0, 255) },
        .{ "rgb(50% 50 20%)", Color.initRgb(128, 50, 51) },
        .{ "rgb(33.333%,46.666%,93.333%)", Color.initRgb(85, 119, 238) },
        .{ "RGB(254, 203, 231)", Color.initRgb(254, 203, 231) },
        .{ "RgB(254, 203, 231)", Color.initRgb(254, 203, 231) },
        .{ "rgb(3.141592653, 110, 201)", Color.initRgb(3, 110, 201) },
        .{ "rgb(254, 150.829521289232389, 210)", Color.initRgb(254, 151, 210) },
        .{ "rgb(96, 255, 0.2)", Color.initRgb(96, 255, 0) },
        .{ "rgb(0.0, 129.82, 231.092)", Color.initRgb(0, 130, 231) },
        .{ "rgb(0.0, 129.82, 231.092, 0.5)", Color.initRgba(0, 130, 231, 128) },
        .{ "rgb(290.2, 255.9, 300.0)", Color.initRgb(255, 255, 255) },
        .{ "red", Color.initRgb(255, 0, 0) },
        .{ " red ", Color.initRgb(255, 0, 0) },
        .{ "RED", Color.initRgb(255, 0, 0) },
        .{ "ReD", Color.initRgb(255, 0, 0) },
        .{ "cornflowerblue", Color.initRgb(100, 149, 237) },
        .{ "transparent", Color.initRgba(0, 0, 0, 0) },
        .{ "rgba(10, 20, 30, 0.5)", Color.initRgba(10, 20, 30, 128) },
        .{ "rgba(10 20 30 0.5)", Color.initRgba(10, 20, 30, 128) },
        .{ "rgba(10 20 30 / 0.5)", Color.initRgba(10, 20, 30, 128) },
        .{ "rgba(10, 20, 30, 5%)", Color.initRgba(10, 20, 30, 13) },
        .{ "rgba(3.141592653, 110, 201, 1.0)", Color.initRgba(3, 110, 201, 255) },
        .{ "rgba(0.0, 129.82, 231.092, 1.5)", Color.initRgba(0, 130, 231, 255) },
        .{ "rgba(10, 20, 30, -2)", Color.initRgba(10, 20, 30, 0) },
        .{ "rgba(10, 20, 30, 2)", Color.initRgba(10, 20, 30, 255) },
        .{ "rgb(10, 20, 30, 0.5)", Color.initRgba(10, 20, 30, 128) },
        .{ "hsl(120, 100%, 75%)", Color.initRgba(128, 255, 128, 255) },
        .{ "hsl(60, 100%, 50%)", Color.initRgba(255, 255, 0, 255) },
        .{ "hsl(360, 100%, 100%)", Color.initRgba(255, 255, 255, 255) },
        .{ "hsl(800, 150%, -50%)", Color.initRgba(0, 0, 0, 255) },
        .{ "hsla(120, 100%, 75%, 0.5)", Color.initRgba(128, 255, 128, 128) },
        .{ "hsl(120, 100%, 75%, 0.5)", Color.initRgba(128, 255, 128, 128) },
        .{ "hsl(120 100% 75% / 0.5)", Color.initRgba(128, 255, 128, 128) },
        .{ "hsl(230, 57%, 54%)", Color.initRgba(71, 93, 205, 255) },
        .{ "hsl(120.152, 100%, 75%)", Color.initRgba(128, 255, 128, 255) },
        .{ "hsla(120.152, 100%, 75%, 0.5)", Color.initRgba(128, 255, 128, 128) },
        .{ "hsl(1turn, 100%, 100%)", Color.initRgba(255, 255, 255, 255) },
        .{ "hsl(0.25turn, 100%, 50%)", Color.initRgba(128, 255, 0, 255) },
        .{ "hsl(90deg, 100%, 50%)", Color.initRgba(128, 255, 0, 255) },
        .{ "hsl(90deg, 1, 0.5)", Color.initRgba(128, 255, 0, 255) },
        .{ "hsla(120deg, 75%, 75%, 100%)", Color.initRgba(143, 239, 143, 255) },
        .{ "hsla(480deg, 75%, 75%, 100%)", Color.initRgba(143, 239, 143, 255) },
        // Examples from https://www.w3.org/TR/css-color-4/#the-hwb-notation
        .{ "hwb(150 20% 10%)", Color.initRgba(51, 230, 140, 255) },
        .{ "hwb(150 20% 10% / 0.2)", Color.initRgba(51, 230, 140, 51) },
        .{ "hwb(45 40% 80%)", Color.initRgba(85, 85, 85, 255) },
        .{ "hwb(45 40% 80% / 0.9)", Color.initRgba(85, 85, 85, 230) },
        // Random examples generated with
        // https://www.w3schools.com/colors/colors_hwb.asp
        .{ "hwb(360 82% 2%)", Color.initRgba(250, 209, 209, 255) },
        .{ "hwb(74 9% 13%)", Color.initRgba(175, 222, 23, 255) },
        .{ "hwb(150 20 10)", Color.initRgba(51, 230, 140, 255) },
    };
    for (ok) |c| {
        try std.testing.expectEqualDeep(c[1], try Color.fromStr(c[0]));
    }
}

test "color errors" {
    const bad = [_]struct { []const u8, anyerror }{
        .{ "text", error.InvalidValue },
        .{ "#CD853F icc-color(acmecmyk, 0.11, 0.48, 0.83, 0.00)", error.UnexpectedData },
        .{ "red icc-color(acmecmyk, 0.11, 0.48, 0.83, 0.00)", error.UnexpectedData },
        .{ "rgb(-0\x0d", error.InvalidNumber },
        .{ "#9\xdf\x9epx! ;", error.InvalidValue },
        .{ "rgb(50%, 50, 20%)", error.InvalidValue },
        .{ "rgb(140%, -10mm, 130pt)", error.InvalidNumber },
        .{ "hwb(150, 20%, 10%)", error.InvalidNumber },
    };
    for (bad) |c| {
        try std.testing.expectError(c[1], Color.fromStr(c[0]));
    }
}

test "tryParseColor does not advance on error" {
    var s = Stream{ .text = "nope" };
    try std.testing.expect(tryParseColor(&s) == null);
    try std.testing.expectEqual(@as(usize, 0), s.pos);
    var s2 = Stream{ .text = "red,blue" };
    try std.testing.expectEqualDeep(Color.initRgb(255, 0, 0), tryParseColor(&s2).?);
    try std.testing.expectEqual(@as(usize, 3), s2.pos);
}
