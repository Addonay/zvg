//! Port of filtra_kernels/src/alpha.rs: the `SourceAlpha` input.

const simd = @import("simd.zig");

const Source = simd.Source;
const Target = simd.Target;

/// The `SourceAlpha` input: the alpha of each pixel, with black color.
pub fn alpha(src: Source, dst: Target) void {
    // `u32::from_ne_bytes([0, 0, 0, 255])`, which is little-endian here.
    const alpha_mask: u32 = 0xff00_0000;
    var it: simd.PixelChunks(1) = .init(.{src}, dst);

    while (it.next()) |item| {
        const pixels: simd.U32x8 = @bitCast(simd.loadBytes(item.inputs[0]));
        const masked = pixels & @as(simd.U32x8, @splat(alpha_mask));
        item.output.* = @bitCast(masked);
    }
}
