//! Port of tiny-skia/path/src/scalar.rs, floating_point.rs and the
//! `strict-num` helpers. The strict-num types are plain `f32`; where Rust
//! validates or clamps them, the helpers below do the same.
const std = @import("std");

pub const SCALAR_MAX: f32 = 3.402823466e+38;
pub const SCALAR_NEARLY_ZERO: f32 = 1.0 / @as(f32, 1 << 12);
pub const SCALAR_ROOT_2_OVER_2: f32 = 0.707106781;
pub const FLOAT_PI: f32 = 3.14159265;

/// The vector types of `f32x2_t.rs` and `f32x4_t.rs`.
pub const f32x2 = @Vector(2, f32);
pub const f32x4 = @Vector(4, f32);

const MAX_I32_FITS_IN_F32: f32 = 2147483520.0;
const MIN_I32_FITS_IN_F32: f32 = -MAX_I32_FITS_IN_F32;

/// Rust's `f32::min`: a NaN argument is ignored.
pub fn stdMin(a: f32, b: f32) f32 {
    if (a != a) return b;
    if (b != b) return a;
    return if (a < b) a else b;
}

/// Rust's `f32::max`: a NaN argument is ignored.
pub fn stdMax(a: f32, b: f32) f32 {
    if (a != a) return b;
    if (b != b) return a;
    return if (a > b) a else b;
}

/// A faster and more forgiving min, from `f32x2_t.rs`. Does not care about NaN.
pub fn pmax(a: f32, b: f32) f32 {
    return if (a < b) b else a;
}

/// A faster and more forgiving min, from `f32x2_t.rs`. Does not care about NaN.
pub fn pmin(a: f32, b: f32) f32 {
    return if (b < a) b else a;
}

/// `f32x2::abs`.
pub fn f32x2Abs(a: f32x2) f32x2 {
    return .{ @abs(a[0]), @abs(a[1]) };
}

/// `f32x2::min`.
pub fn f32x2Min(a: f32x2, b: f32x2) f32x2 {
    return .{ pmin(a[0], b[0]), pmin(a[1], b[1]) };
}

/// `f32x2::max`.
pub fn f32x2Max(a: f32x2, b: f32x2) f32x2 {
    return .{ pmax(a[0], b[0]), pmax(a[1], b[1]) };
}

/// `f32x2::max_component`.
pub fn f32x2MaxComponent(a: f32x2) f32 {
    return pmax(a[0], a[1]);
}

/// `Scalar::half`.
pub fn half(x: f32) f32 {
    return x * 0.5;
}

/// `Scalar::ave`.
pub fn ave(x: f32, other: f32) f32 {
    return (x + other) * 0.5;
}

/// `Scalar::sqr`.
pub fn sqr(x: f32) f32 {
    return x * x;
}

/// `Scalar::invert`.
pub fn invert(x: f32) f32 {
    return 1.0 / x;
}

/// `Scalar::bound`. A non-panicking clamp; returns `max` for NaN.
pub fn bound(x: f32, min: f32, max: f32) f32 {
    return stdMax(stdMin(max, x), min);
}

/// `Scalar::is_nearly_equal`.
pub fn isNearlyEqual(x: f32, other: f32) bool {
    return @abs(x - other) <= SCALAR_NEARLY_ZERO;
}

/// `Scalar::is_nearly_equal_within_tolerance`.
pub fn isNearlyEqualWithinTolerance(x: f32, other: f32, tolerance: f32) bool {
    return @abs(x - other) <= tolerance;
}

/// `Scalar::is_nearly_zero`.
pub fn isNearlyZero(x: f32) bool {
    return isNearlyZeroWithinTolerance(x, SCALAR_NEARLY_ZERO);
}

/// `Scalar::is_nearly_zero_within_tolerance`.
pub fn isNearlyZeroWithinTolerance(x: f32, tolerance: f32) bool {
    return @abs(x) <= tolerance;
}

/// `Scalar::almost_dequal_ulps`, with the fixed 16 ULPs of SkPathOpsTypes.
pub fn almostDequalUlps(x: f32, other: f32) bool {
    return approxEqUlps(x, other, 16);
}

/// The 2s complement of the bits of a float, for comparing floats.
pub fn f32AsTwosComplement(x: f32) i32 {
    return signBitTo2sCompliment(@as(i32, @bitCast(x)));
}

/// Converts a sign-bit int into a 2s complement int; also turns -0 into 0.
fn signBitTo2sCompliment(x0: i32) i32 {
    var x = x0;
    if (x < 0) {
        x &= 0x7FFFFFFF;
        x = -%x;
    }
    return x;
}

/// True when `a` and `b` are within `ulps` of each other, in the float ordering.
pub fn approxEqUlps(a: f32, b: f32, ulps: i32) bool {
    const a_bits = f32AsTwosComplement(a);
    const b_bits = f32AsTwosComplement(b);
    return a_bits < b_bits +% ulps and b_bits < a_bits +% ulps;
}

/// True when `a` is within `ulps` of zero, in the float ordering.
pub fn approxZeroUlps(a: f32, ulps: i32) bool {
    return approxEqUlps(a, 0, ulps);
}

/// `IsValidLength` of usvg: positive and finite.
pub fn isValidLength(x: f32) bool {
    return x > 0 and std.math.isFinite(x);
}

/// `FiniteF32::new`.
pub fn finite(n: f32) ?f32 {
    return if (std.math.isFinite(n)) n else null;
}

/// `NormalizedF32::new`: a finite value in [0, 1].
pub fn normalized(n: f32) ?f32 {
    return if (std.math.isFinite(n) and n >= 0 and n <= 1) n else null;
}

/// `NormalizedF32::new_clamped`. Returns zero for NaN or infinity.
pub fn normalizedClamped(n: f32) f32 {
    if (!std.math.isFinite(n)) return 0;
    return clampF32(0.0, n, 1.0);
}

/// `NormalizedF32Exclusive::new`: a value in (0, 1).
pub fn normalizedExclusive(n: f32) ?f32 {
    return if (n > 0 and n < 1) n else null;
}

/// `NormalizedF32Exclusive::new_bounded`. Returns zero for NaN or infinity.
pub fn normalizedExclusiveBounded(n: f32) f32 {
    return bound(n, std.math.floatEps(f32), 1.0 - std.math.floatEps(f32));
}

/// `NonZeroPositiveF32::new`: finite and > 0.
pub fn nonZeroPositive(n: f32) ?f32 {
    return if (std.math.isFinite(n) and n > 0) n else null;
}

/// `PositiveF32::new`: finite and >= 0.
pub fn positive(n: f32) ?f32 {
    return if (std.math.isFinite(n) and n >= 0) n else null;
}

fn clampF32(min: f32, v: f32, max: f32) f32 {
    if (v < min) return min;
    if (v > max) return max;
    return v;
}

/// `SaturateCast<f32> for i32`: returns MAX for NaN.
pub fn saturateFromF32(x0: f32) i32 {
    var x = if (x0 < MAX_I32_FITS_IN_F32) x0 else MAX_I32_FITS_IN_F32;
    x = if (x > MIN_I32_FITS_IN_F32) x else MIN_I32_FITS_IN_F32;
    return std.math.lossyCast(i32, x);
}

/// `SaturateCast<f64> for i32`: returns i32::MAX for NaN.
pub fn saturateFromF64(x0: f64) i32 {
    var x = if (x0 < @as(f64, std.math.maxInt(i32))) x0 else @as(f64, std.math.maxInt(i32));
    x = if (x > @as(f64, std.math.minInt(i32))) x else @as(f64, std.math.minInt(i32));
    return std.math.lossyCast(i32, x);
}

/// `SaturateRound::saturate_floor` for f32.
pub fn saturateFloor(x: f32) i32 {
    return saturateFromF32(@floor(x));
}

/// `SaturateRound::saturate_ceil` for f32.
pub fn saturateCeil(x: f32) i32 {
    return saturateFromF32(@ceil(x));
}

/// `SaturateRound::saturate_round` for f32.
pub fn saturateRound(x: f32) i32 {
    return saturateFromF32(@floor(x) + 0.5);
}

/// `NormalizedF32Exclusive` is a plain f32 here; this is `ANY`, the value `HALF`.
pub const NORMALIZED_EXCLUSIVE_ANY: f32 = 0.5;

test "bound ignores NaN like Rust" {
    try std.testing.expectEqual(@as(f32, 1.0), bound(std.math.nan(f32), 0.0, 1.0));
    try std.testing.expectEqual(@as(f32, 1.0), bound(std.math.inf(f32), 0.0, 1.0));
    try std.testing.expectEqual(@as(f32, 0.0), bound(-std.math.inf(f32), 0.0, 1.0));
    try std.testing.expectEqual(std.math.floatEps(f32), bound(std.math.floatEps(f32), 0.0, 1.0));
    try std.testing.expectEqual(@as(f32, 0.5), bound(0.5, 0.0, 1.0));
    try std.testing.expectEqual(@as(f32, 0.0), bound(-1.0, 0.0, 1.0));
    try std.testing.expectEqual(@as(f32, 1.0), bound(2.0, 0.0, 1.0));
}
