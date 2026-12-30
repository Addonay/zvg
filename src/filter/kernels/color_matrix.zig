//! Port of filtra_kernels/src/color_matrix.rs: `feColorMatrix`.

const simd = @import("simd.zig");

const F32x8 = simd.F32x8;
const Source = simd.Source;
const Target = simd.Target;

/// `feColorMatrix`, with every `type` given as its matrix.
pub fn colorMatrix(src: Source, dst: Target, matrix: *const [20]f32) void {
    var m: [20]F32x8 = undefined;
    for (matrix, &m) |value, *lane| lane.* = simd.splat(value);

    var it: simd.PixelChunks(1) = .init(.{src}, dst);
    while (it.next()) |item| {
        const color = simd.unpremultiply(simd.unpack(item.inputs[0]));
        const transformed = [4]F32x8{
            transform(&m, 0, color),
            transform(&m, 1, color),
            transform(&m, 2, color),
            transform(&m, 3, color),
        };

        simd.pack(simd.premultiply(transformed), item.output);
    }
}

/// One row of the matrix applied to the color: `m0·r + m1·g + m2·b + m3·a + m4`.
fn transform(m: *const [20]F32x8, channel: usize, color: [4]F32x8) F32x8 {
    const row = m[channel * 5 ..][0..5];
    const r, const g, const b, const a = color;

    return @mulAdd(F32x8, row[0], r, @mulAdd(F32x8, row[1], g, @mulAdd(F32x8, row[2], b, @mulAdd(F32x8, row[3], a, row[4]))));
}
