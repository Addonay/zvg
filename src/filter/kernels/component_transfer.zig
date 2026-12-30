//! Port of filtra_kernels/src/component_transfer.rs: `feComponentTransfer`.

const simd = @import("simd.zig");

const F32x4 = simd.F32x4;
const F32x8 = simd.F32x8;
const I32x8 = simd.I32x8;
const Source = simd.Source;
const Target = simd.Target;

/// `feComponentTransfer`, with every function given as piecewise linear segments.
pub fn componentTransfer(src: Source, dst: Target, functions: [4][]const [2]f32) void {
    const opaque_alpha = simd.splat(255.0);

    var it: simd.PixelChunks(1) = .init(.{src}, dst);
    while (it.next()) |item| {
        const r, const g, const b, const a = simd.unpack(item.inputs[0]);
        const divisor = simd.maxS(a, 1.0);
        const remapped = [4]F32x8{
            remap(r, divisor, functions[0]),
            remap(g, divisor, functions[1]),
            remap(b, divisor, functions[2]),
            remap(a, opaque_alpha, functions[3]),
        };

        simd.pack(simd.premultiply(remapped), item.output);
    }
}

fn remap(value: F32x8, alpha: F32x8, regions: []const [2]f32) F32x8 {
    const count: f32 = @floatFromInt(regions.len);
    // A quotient of whole numbers is exact on a region boundary, so values on one don't
    // fall into the region before it.
    const position = value * simd.splat(count) / alpha;
    const region = simd.minS(position, count - 1.0);
    const floored = @floor(region);
    const values = regionValues(regions, floored);

    return @mulAdd(F32x8, position - floored, values[1] - values[0], values[0]);
}

/// The start and the end of the region that each lane is in.
fn regionValues(regions: []const [2]f32, region: F32x8) [2]F32x8 {
    if (regions.len == 1) {
        return .{ simd.splat(regions[0][0]), simd.splat(regions[0][1]) };
    }

    var starts: [8]f32 = undefined;
    var ends: [8]f32 = undefined;
    const indices: I32x8 = simd.cvtt(region);

    inline for (0..8) |lane| {
        const index: usize = @intCast(indices[lane]);
        starts[lane] = regions[index][0];
        ends[lane] = regions[index][1];
    }

    return .{ starts, ends };
}
