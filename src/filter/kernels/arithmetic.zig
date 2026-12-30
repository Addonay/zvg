//! Port of filtra_kernels/src/arithmetic.rs: the arithmetic operator of `feComposite`.

const simd = @import("simd.zig");

const F32x8 = simd.F32x8;
const Source = simd.Source;
const Target = simd.Target;

/// `feComposite` with `operator="arithmetic"`, with `k` as the four coefficients.
pub fn arithmetic(inputs: [2]Source, dst: Target, k: [4]f32) void {
    const k1 = simd.splat(k[0] / 255.0);
    const k2 = simd.splat(k[1]);
    const k3 = simd.splat(k[2]);
    const k4 = simd.splat(k[3] * 255.0);

    var it: simd.PixelChunks(2) = .init(inputs, dst);
    while (it.next()) |item| {
        const s = simd.unpack(item.inputs[0]);
        const b = simd.unpack(item.inputs[1]);
        const alpha = simd.minS(simd.maxS(formula(k1, k2, k3, k4, s[3], b[3]), 0.0), 255.0);

        simd.pack(.{
            color(k1, k2, k3, k4, s[0], b[0], alpha),
            color(k1, k2, k3, k4, s[1], b[1], alpha),
            color(k1, k2, k3, k4, s[2], b[2], alpha),
            alpha,
        }, item.output);
    }
}

/// A color: the formula, clamped to 0 and to the alpha.
fn color(k1: F32x8, k2: F32x8, k3: F32x8, k4: F32x8, a1: F32x8, a2: F32x8, alpha: F32x8) F32x8 {
    return @min(@max(formula(k1, k2, k3, k4, a1, a2), @as(F32x8, @splat(0.0))), alpha);
}

/// `k1·i1·i2 + k2·i1 + k3·i2 + k4`, with each product fused as the AVX2 build fuses it.
fn formula(k1: F32x8, k2: F32x8, k3: F32x8, k4: F32x8, a1: F32x8, a2: F32x8) F32x8 {
    return @mulAdd(F32x8, k1 * a1, a2, @mulAdd(F32x8, k2, a1, @mulAdd(F32x8, k3, a2, k4)));
}
