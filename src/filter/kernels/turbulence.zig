//! Port of filtra_kernels/src/turbulence.rs: `feTurbulence`, Perlin noise with octaves.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("../core.zig");
const simd = @import("simd.zig");
const pixmap = @import("pixmap.zig");

const F32x4 = simd.F32x4;
const F32x8 = simd.F32x8;
const I32x8 = simd.I32x8;
const Target = simd.Target;

/// `feTurbulence`, sampled at the corner of each pixel with the smallest noise coordinates.
pub fn turbulence(arena: Allocator, dst: Target, t: *const core.Turbulence) Allocator.Error!void {
    const lattice = Lattice.init(t.seed);
    const noise = try Noise.init(arena, t);

    try turbulenceInner(arena, &lattice, &noise, dst);
}

// The spec allows clamping the number of octaves (§9.21); later octaves change the result by
// less than 2⁻²⁴.
const MAX_OCTAVES: u32 = 24;

const B_SIZE: usize = 0x100;
const PERLIN_N: f64 = 4096.0;

const RAND_M: i64 = 2147483647;
const RAND_A: i64 = 16807;
const RAND_Q: i64 = 127773;
const RAND_R: i64 = 2836;

fn turbulenceInner(arena: Allocator, lattice: *const Lattice, noise: *const Noise, dst: Target) Allocator.Error!void {
    const rect = dst.rect();
    const point_count: usize = @intCast(@max(rect.x1 - rect.x0, 0));

    const points = try arena.alloc(f64, point_count);
    for (points, 0..) |*point, i| {
        const x: f64 = @floatFromInt(rect.x0 + @as(i32, @intCast(i)));
        point.* = (x - noise.origin[0]) * noise.frequency[0];
    }

    // Four channels for each of the points, in groups of eight points.
    const sums = try arena.alloc(f32, (point_count + 7) / 8 * 32);
    @memset(sums, 0);

    var rows = dst.rowsMut();
    while (rows.next()) |r| {
        @memset(sums, 0);

        const point_y = (@as(f64, @floatFromInt(r.y)) - noise.origin[1]) * noise.frequency[1];
        var factor: f64 = 1.0;

        for (noise.stitches) |stitch| {
            const cell_y = latticeCell(point_y * factor + PERLIN_N);
            var by0 = cell_y.index;
            var by1 = by0 +% 1;

            if (stitch) |s| {
                by0 = wrap(by0, s.wrap_y, s.height);
                by1 = wrap(by1, s.wrap_y, s.height);
            }

            const by0_byte: u8 = @truncate(@as(u64, @bitCast(by0)));
            const by1_byte: u8 = @truncate(@as(u64, @bitCast(by1)));
            const sy = sCurve(cell_y.offset);
            const ry0: F32x4 = @splat(cell_y.offset);
            const ry1: F32x4 = @splat(cell_y.offset - 1.0);
            const weight: f32 = @floatCast(1.0 / factor);

            for (points, 0..) |point_x, pi| {
                const cell_x = latticeCell(point_x * factor + PERLIN_N);
                var bx0 = cell_x.index;
                var bx1 = bx0 +% 1;

                if (stitch) |s| {
                    bx0 = wrap(bx0, s.wrap_x, s.width);
                    bx1 = wrap(bx1, s.wrap_x, s.width);
                }

                const i_sel = lattice.selector[@as(u8, @truncate(@as(u64, @bitCast(bx0))))];
                const j_sel = lattice.selector[@as(u8, @truncate(@as(u64, @bitCast(bx1))))];
                const sx = sCurve(cell_x.offset);
                const rx0: F32x4 = @splat(cell_x.offset);
                const rx1: F32x4 = @splat(cell_x.offset - 1.0);

                const d00 = corner(lattice, i_sel, by0_byte) * combine4(rx0, ry0);
                const d10 = corner(lattice, j_sel, by0_byte) * combine4(rx1, ry0);
                const d01 = corner(lattice, i_sel, by1_byte) * combine4(rx0, ry1);
                const d11 = corner(lattice, j_sel, by1_byte) * combine4(rx1, ry1);
                const a = d00 + (d10 - d00) * simd.splat(sx);
                const b = d01 + (d11 - d01) * simd.splat(sx);
                const blended = a + (b - a) * simd.splat(sy);
                const halves = split4(blended);
                const value = halves[0] + halves[1];
                const magnitude = if (noise.fractal) value else @abs(value);

                const sum = sums[pi * 4 ..][0..4];
                const current: F32x4 = sum.*;
                sum.* = @mulAdd(F32x4, magnitude, @splat(weight), current);
            }

            factor *= 2.0;
        }

        var chunks: simd.ChunkIter(0) = .init(.{}, r.row);
        while (chunks.next()) |item| {
            const block = sums[item.index * 32 ..][0..32];
            const v0: F32x8 = block[0..8].*;
            const v1: F32x8 = block[8..16].*;
            const v2: F32x8 = block[16..24].*;
            const v3: F32x8 = block[24..32].*;

            const even0 = unzipLow(v0, v1);
            const odd0 = unzipHigh(v0, v1);
            const even1 = unzipLow(v2, v3);
            const odd1 = unzipHigh(v2, v3);

            const channels = [4]F32x8{
                channelValue(noise.fractal, unzipLow(even0, even1)),
                channelValue(noise.fractal, unzipLow(odd0, odd1)),
                channelValue(noise.fractal, unzipHigh(even0, even1)),
                channelValue(noise.fractal, unzipHigh(odd0, odd1)),
            };

            simd.pack(simd.premultiply(channels), item.output);
        }
    }
}

/// The value of a channel of noise, mapped from −1…1 to 0…1 for fractal noise.
fn channelValue(fractal: bool, c: F32x8) F32x8 {
    if (fractal) return (c + simd.splat(1.0)) * simd.splat(0.5);
    return c;
}

/// The gradient of the lattice corner `(i + b)`, with the x-components of the four channels, then
/// the y-components.
fn corner(lattice: *const Lattice, i: u8, b: u8) F32x8 {
    return lattice.gradients[lattice.selector[i +% b]];
}

/// Two 4-lane vectors, the first in the low half.
fn combine4(low: F32x4, high: F32x4) F32x8 {
    return std.simd.join(low, high);
}

fn split4(v: F32x8) [2]F32x4 {
    return .{ std.simd.extract(v, 0, 4), std.simd.extract(v, 4, 4) };
}

/// The even lanes of `a` followed by those of `b`.
fn unzipLow(a: F32x8, b: F32x8) F32x8 {
    const mask: @Vector(8, i32) = .{ 0, 2, 4, 6, -1, -3, -5, -7 };
    return @shuffle(f32, a, b, mask);
}

/// The odd lanes of `a` followed by those of `b`.
fn unzipHigh(a: F32x8, b: F32x8) F32x8 {
    const mask: @Vector(8, i32) = .{ 1, 3, 5, 7, -2, -4, -6, -8 };
    return @shuffle(f32, a, b, mask);
}

/// The random lattice: gradients for each channel, and a shuffled selector.
const Lattice = struct {
    selector: [B_SIZE]u8,
    // Each entry holds the x-components of the four channels' gradients, then the y-components,
    // so one load serves all channels and the two halves add up to the dot products.
    gradients: [B_SIZE]F32x8,

    fn init(seed: i64) Lattice {
        var rng = Rng{ .seed = setupSeed(seed) };
        var gradients: [B_SIZE][8]f32 = undefined;

        // The setup of SVG 1.1 (§15.24), which all implementations kept: Filter Effects 1 redraws
        // vectors that are zero or longer than 1, which gives a different pattern for a seed.
        for (0..4) |channel| {
            for (&gradients) |*gradient| {
                const x = component(&rng);
                const y = component(&rng);
                const length = @sqrt(x * x + y * y);

                // The reference code divides a zero vector by its zero length, which gives NaN; it
                // stays zero instead.
                const normalized_x = if (length > 0.0) x / length else x;
                const normalized_y = if (length > 0.0) y / length else y;
                gradient[channel] = @floatCast(normalized_x);
                gradient[channel + 4] = @floatCast(normalized_y);
            }
        }

        var selector: [B_SIZE]u8 = undefined;
        for (&selector, 0..) |*slot, i| slot.* = @intCast(i);

        var i: usize = B_SIZE - 1;
        while (i > 0) : (i -= 1) {
            const j: usize = @intCast(@rem(rng.next(), B_SIZE));
            std.mem.swap(u8, &selector[i], &selector[j]);
        }

        var lattice_gradients: [B_SIZE]F32x8 = undefined;
        for (&lattice_gradients, gradients) |*out, in| out.* = in;

        return .{ .selector = selector, .gradients = lattice_gradients };
    }
};

/// A component of a random gradient, in −1…1.
fn component(rng: *Rng) f64 {
    const v = @rem(rng.next(), 2 * @as(i64, B_SIZE)) - @as(i64, B_SIZE);
    return @as(f64, @floatFromInt(v)) / @as(f64, B_SIZE);
}

const Rng = struct {
    seed: i64,

    fn next(self: *Rng) i64 {
        self.seed = random(self.seed);
        return self.seed;
    }
};

fn setupSeed(seed: i64) i64 {
    const positive = if (seed <= 0) -@rem(seed, RAND_M - 1) + 1 else seed;
    return @min(positive, RAND_M - 1);
}

fn random(seed: i64) i64 {
    const result = RAND_A * @rem(seed, RAND_Q) - RAND_R * @divTrunc(seed, RAND_Q);

    return if (result <= 0) result + RAND_M else result;
}

/// The stitching of one octave: the size of the tile in lattice cells, and where it wraps.
const Stitch = struct {
    width: i64,
    height: i64,
    wrap_x: i64,
    wrap_y: i64,
};

/// The frequencies, origin and stitches that the noise is sampled with.
const Noise = struct {
    frequency: [2]f64,
    stitches: []const ?Stitch,
    fractal: bool,
    origin: [2]f64,

    fn init(arena: Allocator, t: *const core.Turbulence) Allocator.Error!Noise {
        var origin = [2]f64{ t.origin[0], t.origin[1] };
        var frequency = [2]f64{ t.base_frequency[0], t.base_frequency[1] };
        const octaves: usize = @min(t.octaves, MAX_OCTAVES);
        const stitches = try arena.alloc(?Stitch, octaves);
        @memset(stitches, null);

        if (t.stitch_tile) |tile| {
            const edges = [2][2]f64{
                .{ @floatFromInt(tile.x0), @floatFromInt(tile.x1) },
                .{ @floatFromInt(tile.y0), @floatFromInt(tile.y1) },
            };
            const size = [2]f64{ edges[0][1] - edges[0][0], edges[1][1] - edges[1][0] };
            frequency = .{
                std.math.copysign(stitchFrequency(@abs(frequency[0]), size[0]), frequency[0]),
                std.math.copysign(stitchFrequency(@abs(frequency[1]), size[1]), frequency[1]),
            };

            // A negative frequency flips the noise, which then starts at the far edge of the tile.
            var start_end: [2]f64 = undefined;
            for (0..2) |axis| {
                const a = (edges[axis][0] - origin[axis]) * frequency[axis];
                const b = (edges[axis][1] - origin[axis]) * frequency[axis];
                start_end[axis] = @min(a, b);
            }
            const x = start_end[0];
            const y = start_end[1];

            const width = std.math.lossyCast(i64, size[0] * @abs(frequency[0]) + 0.5);
            const height = std.math.lossyCast(i64, size[1] * @abs(frequency[1]) + 0.5);

            var stitch = Stitch{
                .width = width,
                .height = height,
                .wrap_x = std.math.lossyCast(i64, x + PERLIN_N + @as(f64, @floatFromInt(width))),
                .wrap_y = std.math.lossyCast(i64, y + PERLIN_N + @as(f64, @floatFromInt(height))),
            };

            // The reference code's integers overflow for huge frequencies; these wrap instead.
            for (stitches) |*octave| {
                octave.* = stitch;
                stitch = Stitch{
                    .width = stitch.width *% 2,
                    .height = stitch.height *% 2,
                    .wrap_x = stitch.wrap_x *% 2 -% @as(i64, @intFromFloat(PERLIN_N)),
                    .wrap_y = stitch.wrap_y *% 2 -% @as(i64, @intFromFloat(PERLIN_N)),
                };
            }
        }

        // Where the frequency is negative, the corner with the smallest noise coordinates is the
        // right or bottom one.
        for (&origin, frequency) |*o, f| {
            if (f < 0.0) o.* -= 1.0;
        }

        return .{
            .frequency = frequency,
            .stitches = stitches,
            .fractal = t.fractal_noise,
            .origin = origin,
        };
    }
};

fn stitchFrequency(frequency: f64, size: f64) f64 {
    if (frequency == 0.0) return frequency;

    const low = @floor(size * frequency) / size;
    const high = @ceil(size * frequency) / size;

    return if (frequency / low < high / frequency) low else high;
}

const Cell = struct {
    index: i64,
    offset: f32,
};

/// The lattice cell of `t`, and the position within it.
fn latticeCell(t: f64) Cell {
    const cell = @trunc(t);
    const offset: f64 = if (std.math.isFinite(t)) t - cell else 0.0;

    return .{
        .index = std.math.lossyCast(i64, cell),
        .offset = @floatCast(offset),
    };
}

fn sCurve(t: f32) f32 {
    return t * t * (3.0 - 2.0 * t);
}

fn wrap(b: i64, wrap_at: i64, size: i64) i64 {
    return if (b >= wrap_at) b -% size else b;
}
