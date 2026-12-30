//! Port of tiny-skia/src/path64/mod.rs: f64 helpers for cubic/line
//! intersection. The `Scalar64` trait is a set of plain functions here.

const std = @import("std");
const path = @import("../../path/root.zig");

pub const point64 = @import("point64.zig");
pub const cubic64 = @import("cubic64.zig");
pub const line_cubic_intersections = @import("line_cubic_intersections.zig");
pub const quad64 = @import("quad64.zig");

const DBL_EPSILON_ERR: f64 = std.math.floatEps(f64) * 4.0;
const eps32: f32 = std.math.floatEps(f32);
const FLT_EPSILON_HALF: f64 = @as(f64, eps32 / 2.0);
const FLT_EPSILON_CUBED: f64 = @as(f64, eps32 * eps32 * eps32);
const FLT_EPSILON_INVERSE: f64 = 1.0 / @as(f64, eps32);

// Works just like SkTPin, returning `max` for NaN/inf
pub fn bound(x: f64, min: f64, max: f64) f64 {
    return @max(@min(max, x), min);
}

/// Returns true if (a <= x <= b) || (a >= x >= b).
pub fn between(x: f64, a: f64, b: f64) bool {
    std.debug.assert(
        (((a <= x and x <= b) or (a >= x and x >= b)) ==
            ((a - x) * (b - x) <= 0.0)) or
            (preciselyZero(a) and preciselyZero(x) and preciselyZero(b)),
    );

    return (a - x) * (b - x) <= 0.0;
}

pub fn preciselyZero(x: f64) bool {
    return @abs(x) < DBL_EPSILON_ERR;
}

pub fn approximatelyZeroOrMore(x: f64) bool {
    return x > -std.math.floatEps(f64);
}

pub fn approximatelyOneOrLess(x: f64) bool {
    return x < 1.0 + std.math.floatEps(f64);
}

pub fn approximatelyZero(x: f64) bool {
    return @abs(x) < std.math.floatEps(f64);
}

pub fn approximatelyZeroInverse(x: f64) bool {
    return @abs(x) > FLT_EPSILON_INVERSE;
}

pub fn approximatelyZeroCubed(x: f64) bool {
    return @abs(x) < FLT_EPSILON_CUBED;
}

pub fn approximatelyZeroHalf(x: f64) bool {
    return x < FLT_EPSILON_HALF;
}

pub fn approximatelyZeroWhenComparedTo(x: f64, other: f64) bool {
    return x == 0.0 or @abs(x) < @abs(other * @as(f64, eps32));
}

// Use this for comparing Ts in the range of 0 to 1. For general numbers (larger and smaller) use
// AlmostEqualUlps instead.
pub fn approximatelyEqual(x: f64, other: f64) bool {
    return approximatelyZero(x - other);
}

pub fn approximatelyEqualHalf(x: f64, other: f64) bool {
    return approximatelyZeroHalf(x - other);
}

pub fn almostDequalUlps(x: f64, other: f64) bool {
    if (@abs(x) < @as(f64, path.SCALAR_MAX) and @abs(other) < @as(f64, path.SCALAR_MAX)) {
        return path.scalar.almostDequalUlps(@floatCast(x), @floatCast(other));
    } else {
        return @abs(x - other) / @max(@abs(x), @abs(other)) < @as(f64, eps32 * 16.0);
    }
}

pub fn cubeRoot(x: f64) f64 {
    if (approximatelyZeroCubed(x)) {
        return 0.0;
    }

    const result = halleyCbrt3d(@abs(x));
    if (x < 0.0) {
        return -result;
    } else {
        return result;
    }
}

fn halleyCbrt3d(d: f64) f64 {
    var a = cbrt5d(d);
    a = cbrtaHalleyd(a, d);
    a = cbrtaHalleyd(a, d);
    return cbrtaHalleyd(a, d);
}

fn cbrt5d(d: f64) f64 {
    const b1: u32 = 715094163;
    // Write the high word of `d` into the high word of a zero f64 (little endian: px[1]).
    const px: u64 = @bitCast(d);
    const hi: u32 = @intCast(px >> 32);
    const new_hi: u32 = hi / 3 + b1;
    return @bitCast(@as(u64, new_hi) << 32);
}

fn cbrtaHalleyd(a: f64, r: f64) f64 {
    const a3 = a * a * a;
    return a * (a3 + r + r) / (a3 + a3 + r);
}

pub fn interp(a: f64, b: f64, t: f64) f64 {
    return a + (b - a) * t;
}

test "cubeRoot" {
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), cubeRoot(8.0), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, -3.0), cubeRoot(-27.0), 1e-9);
    try std.testing.expectEqual(@as(f64, 0.0), cubeRoot(0.0));
}
