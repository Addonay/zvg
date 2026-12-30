//! Port of tiny-skia/src/color.rs: 8-bit and float colors, premultiplication
//! and the colour spaces used by gradients.

const std = @import("std");
const math = @import("math.zig");
const pipeline = @import("pipeline/root.zig");
const scalar = @import("../path/scalar.zig");

/// 8-bit type for an alpha value. 255 is 100% opaque, zero is 100% transparent.
pub const AlphaU8 = u8;

/// Represents fully transparent AlphaU8 value.
pub const ALPHA_U8_TRANSPARENT: AlphaU8 = 0x00;

/// Represents fully opaque AlphaU8 value.
pub const ALPHA_U8_OPAQUE: AlphaU8 = 0xFF;

/// Represents fully transparent Alpha value.
pub const ALPHA_TRANSPARENT: f32 = 0.0;

/// Represents fully opaque Alpha value.
pub const ALPHA_OPAQUE: f32 = 1.0;

/// A 32-bit RGBA color value.
///
/// Byteorder: RGBA. The layout is the same as four bytes, so pixel
/// buffers can be viewed as slices of this type.
pub const ColorU8 = extern struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8,

    /// Creates a new color.
    pub fn fromRgba(r: u8, g: u8, b: u8, a: u8) ColorU8 {
        return .{ .r = r, .g = g, .b = b, .a = a };
    }

    /// Check that color is opaque.
    ///
    /// Alpha == 255
    pub fn isOpaque(self: *const ColorU8) bool {
        return self.a == ALPHA_U8_OPAQUE;
    }

    /// Converts into a premultiplied color.
    pub fn premultiply(self: *const ColorU8) PremultipliedColorU8 {
        const a = self.a;
        if (a != ALPHA_U8_OPAQUE) {
            return PremultipliedColorU8.fromRgbaUnchecked(
                premultiplyU8(self.r, a),
                premultiplyU8(self.g, a),
                premultiplyU8(self.b, a),
                a,
            );
        } else {
            return PremultipliedColorU8.fromRgbaUnchecked(self.r, self.g, self.b, a);
        }
    }
};

/// A 32-bit premultiplied RGBA color value.
///
/// Byteorder: RGBA. The layout is the same as four bytes.
pub const PremultipliedColorU8 = extern struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8,

    /// A transparent color.
    pub const TRANSPARENT: PremultipliedColorU8 = fromRgbaUnchecked(0, 0, 0, 0);

    /// Creates a new premultiplied color.
    ///
    /// RGB components must be <= alpha.
    pub fn fromRgba(r: u8, g: u8, b: u8, a: u8) ?PremultipliedColorU8 {
        if (r <= a and g <= a and b <= a) {
            return .{ .r = r, .g = g, .b = b, .a = a };
        } else {
            return null;
        }
    }

    /// Creates a new color.
    pub fn fromRgbaUnchecked(r: u8, g: u8, b: u8, a: u8) PremultipliedColorU8 {
        return .{ .r = r, .g = g, .b = b, .a = a };
    }

    /// Check that color is opaque.
    ///
    /// Alpha == 255
    pub fn isOpaque(self: *const PremultipliedColorU8) bool {
        return self.a == ALPHA_U8_OPAQUE;
    }

    /// Returns a demultiplied color.
    pub fn demultiply(self: *const PremultipliedColorU8) ColorU8 {
        const alpha = self.a;
        if (alpha == ALPHA_U8_OPAQUE) {
            return .{ .r = self.r, .g = self.g, .b = self.b, .a = self.a };
        } else {
            const a: f64 = @as(f64, @floatFromInt(alpha)) / 255.0;
            return ColorU8.fromRgba(
                std.math.lossyCast(u8, @as(f64, @floatFromInt(self.r)) / a + 0.5),
                std.math.lossyCast(u8, @as(f64, @floatFromInt(self.g)) / a + 0.5),
                std.math.lossyCast(u8, @as(f64, @floatFromInt(self.b)) / a + 0.5),
                alpha,
            );
        }
    }
};

/// An RGBA color value, holding four floating point components.
///
/// # Guarantees
///
/// - All values are in 0..=1 range.
pub const Color = struct {
    r: f32,
    g: f32,
    b: f32,
    a: f32,

    /// A transparent color.
    pub const TRANSPARENT: Color = .{ .r = 0.0, .g = 0.0, .b = 0.0, .a = 0.0 };
    /// A black color.
    pub const BLACK: Color = .{ .r = 0.0, .g = 0.0, .b = 0.0, .a = 1.0 };
    /// A white color.
    pub const WHITE: Color = .{ .r = 1.0, .g = 1.0, .b = 1.0, .a = 1.0 };

    /// Creates a new color from 4 components.
    ///
    /// All values must be in 0..=1 range.
    pub fn fromRgba(r: f32, g: f32, b: f32, a: f32) ?Color {
        return .{
            .r = scalar.normalized(r) orelse return null,
            .g = scalar.normalized(g) orelse return null,
            .b = scalar.normalized(b) orelse return null,
            .a = scalar.normalized(a) orelse return null,
        };
    }

    /// Creates a new color from 4 components.
    ///
    /// u8 will be divided by 255 to get the float component.
    pub fn fromRgba8(r: u8, g: u8, b: u8, a: u8) Color {
        return .{
            .r = normalizedU8(r),
            .g = normalizedU8(g),
            .b = normalizedU8(b),
            .a = normalizedU8(a),
        };
    }

    /// Sets the red component value.
    ///
    /// The new value will be clipped to the 0..=1 range.
    pub fn setRed(self: *Color, c: f32) void {
        self.r = scalar.normalizedClamped(c);
    }

    /// Sets the green component value.
    ///
    /// The new value will be clipped to the 0..=1 range.
    pub fn setGreen(self: *Color, c: f32) void {
        self.g = scalar.normalizedClamped(c);
    }

    /// Sets the blue component value.
    ///
    /// The new value will be clipped to the 0..=1 range.
    pub fn setBlue(self: *Color, c: f32) void {
        self.b = scalar.normalizedClamped(c);
    }

    /// Sets the alpha component value.
    ///
    /// The new value will be clipped to the 0..=1 range.
    pub fn setAlpha(self: *Color, c: f32) void {
        self.a = scalar.normalizedClamped(c);
    }

    /// Shifts color's opacity.
    ///
    /// Essentially, multiplies color's alpha by opacity.
    ///
    /// `opacity` will be clamped to the 0..=1 range first.
    /// The final alpha will also be clamped.
    pub fn applyOpacity(self: *Color, opacity: f32) void {
        self.a = scalar.normalizedClamped(self.a * bound(opacity, 0.0, 1.0));
    }

    /// Check that color is opaque.
    ///
    /// Alpha == 1.0
    pub fn isOpaque(self: *const Color) bool {
        return self.a == ALPHA_OPAQUE;
    }

    /// Converts into a premultiplied color.
    pub fn premultiply(self: *const Color) PremultipliedColor {
        if (self.isOpaque()) {
            return .{ .r = self.r, .g = self.g, .b = self.b, .a = self.a };
        } else {
            return .{
                .r = scalar.normalizedClamped(self.r * self.a),
                .g = scalar.normalizedClamped(self.g * self.a),
                .b = scalar.normalizedClamped(self.b * self.a),
                .a = self.a,
            };
        }
    }

    /// Converts into `ColorU8`.
    pub fn toColorU8(self: *const Color) ColorU8 {
        const c = colorF32ToU8(self.r, self.g, self.b, self.a);
        return ColorU8.fromRgba(c[0], c[1], c[2], c[3]);
    }
};

/// A premultiplied RGBA color value, holding four floating point components.
///
/// # Guarantees
///
/// - All values are in 0..=1 range.
/// - RGB components are <= A.
pub const PremultipliedColor = struct {
    r: f32,
    g: f32,
    b: f32,
    a: f32,

    /// Returns a demultiplied color.
    pub fn demultiply(self: *const PremultipliedColor) Color {
        const a = self.a;
        if (a == 0.0) {
            return Color.TRANSPARENT;
        } else {
            return .{
                .r = scalar.normalizedClamped(self.r / a),
                .g = scalar.normalizedClamped(self.g / a),
                .b = scalar.normalizedClamped(self.b / a),
                .a = self.a,
            };
        }
    }

    /// Converts into `PremultipliedColorU8`.
    pub fn toColorU8(self: *const PremultipliedColor) PremultipliedColorU8 {
        const c = colorF32ToU8(self.r, self.g, self.b, self.a);
        return PremultipliedColorU8.fromRgbaUnchecked(c[0], c[1], c[2], c[3]);
    }
};

/// Return a*b/255, rounding any fractional bits.
pub fn premultiplyU8(c: u8, a: u8) u8 {
    const prod: u32 = @as(u32, c) * @as(u32, a) + 128;
    return @intCast(((prod + (prod >> 8)) >> 8));
}

fn normalizedU8(v: u8) f32 {
    return @as(f32, @floatFromInt(v)) / 255.0;
}

/// Rust `Scalar::bound`: `max.min(self).max(min)`.
pub fn bound(v: f32, min: f32, max: f32) f32 {
    return @max(@min(v, max), min);
}

fn colorF32ToU8(r: f32, g: f32, b: f32, a: f32) [4]u8 {
    return .{
        std.math.lossyCast(u8, r * 255.0 + 0.5),
        std.math.lossyCast(u8, g * 255.0 + 0.5),
        std.math.lossyCast(u8, b * 255.0 + 0.5),
        std.math.lossyCast(u8, a * 255.0 + 0.5),
    };
}

/// The colorspace used to interpret pixel values.
///
/// This is a very limited subset of SkColorSpace.
pub const ColorSpace = enum {
    /// Linear RGB, the default.  Assumes #7f7f7f is half as bright as #ffffff.
    linear,

    /// Apply a gamma factor of 2.
    ///
    /// This is the fastest gamma correction to apply, and produces reasonable
    /// quality blending.
    gamma2,

    /// Apply a gamma factor of 2.2.
    ///
    /// This is also known as "simple sRGB"; it's very close to the actual gamma
    /// function specified by the sRGB color space, but much faster to compute.
    simple_srgb,

    /// Apply the full sRGB gamma function.
    ///
    /// This does not convert the RGB colors to CIE XYZ for blending; it only
    /// applies the (full) gamma function.
    full_srgb_gamma,

    pub fn expandChannel(self: ColorSpace, x: f32) f32 {
        return switch (self) {
            .linear => x,
            .gamma2 => x * x,
            .simple_srgb => scalar.normalizedClamped(math.approxPowf(x, 2.2)),
            .full_srgb_gamma => blk: {
                const v = if (x <= 0.04045)
                    x / 12.92
                else
                    math.approxPowf((x + 0.055) / 1.055, 2.4);
                break :blk scalar.normalizedClamped(v);
            },
        };
    }

    pub fn expandColor(self: ColorSpace, color: Color) Color {
        var c = color;
        c.r = self.expandChannel(c.r);
        c.g = self.expandChannel(c.g);
        c.b = self.expandChannel(c.b);
        return c;
    }

    pub fn compressChannel(self: ColorSpace, x: f32) f32 {
        return switch (self) {
            .linear => x,
            .gamma2 => scalar.normalizedClamped(@sqrt(x)),
            .simple_srgb => scalar.normalizedClamped(math.approxPowf(x, 0.45454545)),
            .full_srgb_gamma => blk: {
                const v = if (x <= 0.0031308)
                    x * 12.92
                else
                    math.approxPowf(x, 0.416666666) * 1.055 - 0.055;
                break :blk scalar.normalizedClamped(v);
            },
        };
    }

    pub fn expandStage(self: ColorSpace) ?pipeline.Stage {
        return switch (self) {
            .linear => null,
            .gamma2 => .gamma_expand_2,
            .simple_srgb => .gamma_expand_22,
            .full_srgb_gamma => .gamma_expand_srgb,
        };
    }

    pub fn expandDestStage(self: ColorSpace) ?pipeline.Stage {
        return switch (self) {
            .linear => null,
            .gamma2 => .gamma_expand_destination_2,
            .simple_srgb => .gamma_expand_destination_22,
            .full_srgb_gamma => .gamma_expand_destination_srgb,
        };
    }

    pub fn compressStage(self: ColorSpace) ?pipeline.Stage {
        return switch (self) {
            .linear => null,
            .gamma2 => .gamma_compress_2,
            .simple_srgb => .gamma_compress_22,
            .full_srgb_gamma => .gamma_compress_srgb,
        };
    }
};

test "premultiply u8" {
    try std.testing.expectEqualDeep(
        PremultipliedColorU8.fromRgbaUnchecked(2, 3, 5, 40),
        ColorU8.fromRgba(10, 20, 30, 40).premultiply(),
    );
}

test "premultiply u8 opaque" {
    try std.testing.expectEqualDeep(
        PremultipliedColorU8.fromRgbaUnchecked(10, 20, 30, 255),
        ColorU8.fromRgba(10, 20, 30, 255).premultiply(),
    );
}

test "demultiply u8 1" {
    try std.testing.expectEqualDeep(
        ColorU8.fromRgba(13, 19, 32, 40),
        PremultipliedColorU8.fromRgbaUnchecked(2, 3, 5, 40).demultiply(),
    );
}

test "demultiply u8 2" {
    try std.testing.expectEqualDeep(
        ColorU8.fromRgba(10, 20, 30, 255),
        PremultipliedColorU8.fromRgbaUnchecked(10, 20, 30, 255).demultiply(),
    );
}

test "demultiply u8 3" {
    try std.testing.expectEqualDeep(
        ColorU8.fromRgba(217, 140, 77, 180),
        PremultipliedColorU8.fromRgbaUnchecked(153, 99, 54, 180).demultiply(),
    );
}

test "bytemuck casts rgba" {
    const arr = [_]PremultipliedColorU8{
        PremultipliedColorU8.fromRgbaUnchecked(0, 1, 2, 3),
        PremultipliedColorU8.fromRgbaUnchecked(10, 11, 12, 13),
    };
    const bytes = std.mem.sliceAsBytes(&arr);
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 3, 10, 11, 12, 13 }, bytes);
}
