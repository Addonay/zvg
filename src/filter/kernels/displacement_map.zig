//! Port of filtra_kernels/src/displacement_map.rs: `feDisplacementMap`.

const std = @import("std");
const types = @import("../types.zig");
const simd = @import("simd.zig");
const pixmap = @import("pixmap.zig");
const core = @import("../core.zig");

const F32x8 = simd.F32x8;
const I32x8 = simd.I32x8;
const Source = simd.Source;
const Target = simd.Target;

/// `feDisplacementMap`, with `scale` in pixels.
pub fn displacementMap(src: Source, map: Source, dst: Target, scale: [2]f32, channels: [2]types.ColorChannel) void {
    // An infinite scale would make a channel of one half displace by NaN.
    const scale_x = simd.splat(rustClamp(scale[0], -std.math.floatMax(f32), std.math.floatMax(f32)));
    const scale_y = simd.splat(rustClamp(scale[1], -std.math.floatMax(f32), std.math.floatMax(f32)));
    const channel_x: usize = @backingInt(channels[0]);
    const channel_y: usize = @backingInt(channels[1]);
    const lanes: F32x8 = .{ 0, 1, 2, 3, 4, 5, 6, 7 };
    const transparent = [4]u8{ 0, 0, 0, 0 };

    const rects = [_]core.IntRect{map.rect()};
    var segments = pixmap.Segments.init(dst, &rects);
    while (segments.next()) |segment| {
        const pixel_y = simd.splat(@floatFromInt(segment.y));
        var chunks: simd.ChunkIter(1) = .init(.{map.row(segment.y, segment.x0, segment.x1)}, segment.output);

        while (chunks.next()) |item| {
            const channel = simd.unpremultiply(simd.unpack(item.inputs[0]));
            const column_start = segment.x0 + @as(i32, @intCast(8 * item.index));
            const pixel_x = lanes + simd.splat(@floatFromInt(column_start));
            const source_x = displacedIndex(scale_x, channel[channel_x], pixel_x);
            const source_y = displacedIndex(scale_y, channel[channel_y], pixel_y);

            inline for (0..8) |lane| {
                const pixel = src.pixel(source_x[lane], source_y[lane]) orelse &transparent;
                item.output[lane * 4 ..][0..4].* = pixel.*;
            }
        }
    }
}

/// `pixel + round(scale · (channel − ½))`, as an integer coordinate. Rounding the displacement
/// half away from zero treats both directions alike, so that flipping an axis mirrors the result.
fn displacedIndex(scale: F32x8, channel: F32x8, pixel: F32x8) I32x8 {
    const displacement = scale * (channel - simd.splat(0.5));
    return simd.cvtt(@round(displacement) + pixel);
}

/// The Rust `f32::clamp`: NaN stays NaN.
fn rustClamp(x: f32, lo: f32, hi: f32) f32 {
    if (x < lo) return lo;
    if (x > hi) return hi;
    return x;
}
