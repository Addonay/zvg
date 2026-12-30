//! Port of filtra_kernels/src/mul_q15.rs: the product of signed Q15 numbers, rounded to nearest.
//!
//! Every level of the Rust agrees: `pmulhrsw`, the SSE2 emulation and the fallback all compute
//! `(a * b + 2^14) >> 15` and keep the low 16 bits. So `-32768 * -32768` gives `-32768` on all of them.

const simd = @import("simd.zig");

/// The Q15 product of each lane.
pub fn mulQ15(a: simd.I16x16, b: simd.I16x16) simd.I16x16 {
    const wide_a: @Vector(16, i32) = a;
    const wide_b: @Vector(16, i32) = b;
    const rounding: @Vector(16, i32) = @splat(1 << 14);
    const shift: @Vector(16, u5) = @splat(15);
    const product = (wide_a * wide_b + rounding) >> shift;

    return @truncate(product);
}
