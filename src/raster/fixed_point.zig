//! Port of tiny-skia/src/fixed_point.rs. Skia uses fixed points loosely, so
//! they are plain integers here, with the namespaces `fdot6`, `fdot8`, `fdot16`.

const std = @import("std");
const math = @import("math.zig");

/// A 26.6 fixed point.
pub const FDot6 = i32;

/// A 24.8 fixed point.
pub const FDot8 = i32;

/// A 16.16 fixed point.
pub const FDot16 = i32;

/// Largest f32 below 2^31, the value `SaturateCast<f32> for i32` clamps to.
const MAX_I32_FITS_IN_F32: f32 = 2147483520.0;
const MIN_I32_FITS_IN_F32: f32 = -MAX_I32_FITS_IN_F32;

/// tiny_skia_path's `SaturateCast<f32> for i32`. NaN becomes the max value,
/// as in Rust, because `NaN < MAX` is false.
fn saturateFromF32(x0: f32) i32 {
    var x = x0;
    x = if (x < MAX_I32_FITS_IN_F32) x else MAX_I32_FITS_IN_F32;
    x = if (x > MIN_I32_FITS_IN_F32) x else MIN_I32_FITS_IN_F32;
    return @intFromFloat(x);
}

pub const fdot6 = struct {
    pub const ONE: FDot6 = 64;

    pub fn fromI32(n: i32) FDot6 {
        std.debug.assert(@as(i32, math.wrapCast(i16, n)) == n);
        return n << 6;
    }

    pub fn fromF32(n: f32) FDot6 {
        return std.math.lossyCast(i32, n * 64.0);
    }

    pub fn floor(n: FDot6) FDot6 {
        return n >> 6;
    }

    pub fn ceil(n: FDot6) FDot6 {
        return (n + 63) >> 6;
    }

    pub fn round(n: FDot6) FDot6 {
        return (n + 32) >> 6;
    }

    pub fn toFdot16(n: FDot6) FDot16 {
        std.debug.assert((math.leftShift(n, 10) >> 10) == n);
        return math.leftShift(n, 10);
    }

    pub fn div(a: FDot6, b: FDot6) FDot16 {
        std.debug.assert(b != 0);

        if (std.math.cast(i16, a) != null) {
            return @divTrunc(math.leftShift(a, 16), b);
        } else {
            return fdot16.div(a, b);
        }
    }

    pub fn canConvertToFdot16(n: FDot6) bool {
        const max_dot6: i32 = std.math.maxInt(i32) >> (16 - 6);
        // Rust's `abs` wraps for i32::MIN in release builds.
        const a: i32 = if (n < 0) 0 -% n else n;
        return a <= max_dot6;
    }

    pub fn smallScale(value: u8, dot6: FDot6) u8 {
        std.debug.assert(@as(u32, @bitCast(dot6)) <= 64);
        return math.wrapCast(u8, (@as(i32, value) * dot6) >> 6);
    }
};

pub const fdot8 = struct {
    // Extracted from SkScan_Antihair.cpp

    pub fn fromFdot16(x: FDot16) FDot8 {
        return (x + 0x80) >> 8;
    }
};

pub const fdot16 = struct {
    pub const HALF: FDot16 = (1 << 16) / 2;
    pub const ONE: FDot16 = 1 << 16;

    // `fromF32` seems to lack a rounding step. For all fixed-point
    // values, this version is as accurate as possible for (fixed -> float -> fixed). Rounding reduces
    // accuracy if the intermediate floats are in the range that only holds integers (adding 0.5 to an
    // odd integer then snaps to nearest even). Using double for the rounding math gives maximum
    // accuracy for (float -> fixed -> float), but that's usually overkill.
    pub fn fromF32(x: f32) FDot16 {
        return saturateFromF32(x * @as(f32, @floatFromInt(ONE)));
    }

    pub fn floorToI32(x: FDot16) i32 {
        return x >> 16;
    }

    pub fn ceilToI32(x: FDot16) i32 {
        return (x + ONE - 1) >> 16;
    }

    pub fn roundToI32(x: FDot16) i32 {
        return (x + HALF) >> 16;
    }

    // The divide may exceed 32 bits. Clamp to a signed 32 bit result.
    pub fn mul(a: FDot16, b: FDot16) FDot16 {
        return math.wrapCast(i32, (@as(i64, a) * @as(i64, b)) >> 16);
    }

    // The divide may exceed 32 bits. Clamp to a signed 32 bit result.
    pub fn div(numer: FDot6, denom: FDot6) FDot16 {
        const v: i64 = @divTrunc(math.leftShift64(@as(i64, numer), 16), @as(i64, denom));
        const n = math.bound(i64, std.math.minInt(i32), v, std.math.maxInt(i32));
        return @intCast(n);
    }

    pub fn fastDiv(a: FDot6, b: FDot6) FDot16 {
        std.debug.assert((math.leftShift(a, 16) >> 16) == a);
        std.debug.assert(b != 0);
        return @divTrunc(math.leftShift(a, 16), b);
    }
};

test "fdot6 basics" {
    try std.testing.expectEqual(@as(i32, 64), fdot6.fromI32(1));
    try std.testing.expectEqual(@as(i32, 1), fdot6.floor(64));
    try std.testing.expectEqual(@as(i32, 2), fdot6.ceil(65));
    try std.testing.expectEqual(@as(i32, 2), fdot6.round(96));
}

test "fdot16 from f32 saturates" {
    try std.testing.expectEqual(@as(i32, 65536), fdot16.fromF32(1.0));
    try std.testing.expectEqual(@as(i32, 2147483520), fdot16.fromF32(std.math.nan(f32)));
    try std.testing.expectEqual(@as(i32, -2147483520), fdot16.fromF32(-1.0e20));
}
