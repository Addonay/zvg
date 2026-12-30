//! Port of tiny-skia/src/math.rs. Integer shifts and bounds, and the fast
//! approximate powf that Skia uses for gamma.

const std = @import("std");

/// Perfectly safe: a length of 1 is never zero.
pub const LENGTH_U32_ONE: u32 = 1;

/// Shifts `value` left, dropping the bits that fall off the top.
pub fn leftShift(value: i32, shift: i32) i32 {
    return @bitCast(@as(u32, @bitCast(value)) << @intCast(shift));
}

/// 64-bit version of `leftShift`.
pub fn leftShift64(value: i64, shift: i32) i64 {
    return @bitCast(@as(u64, @bitCast(value)) << @intCast(shift));
}

/// Rust `as` between integers: keeps the low bits, two's complement.
pub fn wrapCast(comptime T: type, value: anytype) T {
    const U = @Int(.unsigned, @bitSizeOf(@TypeOf(value)));
    const UT = @Int(.unsigned, @bitSizeOf(T));
    const u: U = @bitCast(value);
    return @bitCast(@as(UT, @truncate(u)));
}

/// Clamps `value` into `min..=max`.
pub fn bound(comptime T: type, min: T, value: T, max: T) T {
    return @max(@min(value, max), min);
}

/// Skia cites http://www.machinedlearnings.com/2011/06/fast-approximate-logarithm-exponential.html
pub fn approxPowf(x: f32, y: f32) f32 {
    if (x == 0.0 or x == 1.0) {
        return x;
    }

    const e: f32 = @as(f32, @floatFromInt(@as(u32, @bitCast(x)))) * (@as(f32, 1.0) / @as(f32, @floatFromInt(@as(u32, 1) << 23)));
    const m: f32 = @bitCast((@as(u32, @bitCast(x)) & 0x007fffff) | 0x3f000000);

    const log2_x: f32 = e - @as(f32, 124.225514990) - @as(f32, 1.498030302) * m - @as(f32, 1.725879990) / (@as(f32, 0.3520887068) + m);

    const x2: f32 = log2_x * y;

    const f: f32 = x2 - @floor(x2);

    var a: f32 = x2 + @as(f32, 121.274057500);
    a -= f * @as(f32, 1.490129070);
    a += @as(f32, 27.728023300) / (@as(f32, 4.84252568) - f);
    a *= @as(f32, @floatFromInt(@as(u32, 1) << 23));

    const inf_bits: f32 = @floatFromInt(@as(u32, @bitCast(std.math.inf(f32))));
    if (a < inf_bits) {
        if (a > 0.0) {
            return @bitCast(std.math.lossyCast(u32, @round(a)));
        } else {
            return 0.0;
        }
    } else {
        return std.math.inf(f32);
    }
}

test "wrapCast" {
    try std.testing.expectEqual(@as(u8, 0xff), wrapCast(u8, @as(i32, -1)));
    try std.testing.expectEqual(@as(i32, 0x100), wrapCast(i32, @as(i64, 0x100)));
}

test "bound" {
    try std.testing.expectEqual(@as(i64, 5), bound(i64, 0, 5, 10));
    try std.testing.expectEqual(@as(i64, 0), bound(i64, 0, -5, 10));
    try std.testing.expectEqual(@as(i64, 10), bound(i64, 0, 50, 10));
}

test "approxPowf" {
    try std.testing.expectEqual(@as(f32, 0.0), approxPowf(0.0, 2.0));
    try std.testing.expectEqual(@as(f32, 1.0), approxPowf(1.0, 2.0));
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), approxPowf(0.5, 2.0), 0.01);
}
