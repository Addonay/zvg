//! Port of filtra_kernels/src/simd.rs: the lane types, the packing of pixels into lanes, and the
//! walks over 32-byte chunks (8 pixels) of the rows.
//!
//! The Rust is generic over the SIMD level and built for several. Here the vectors have a fixed
//! 256-bit width (8 f32 lanes, 16 u16 lanes, 32 u8 lanes), and the fused `mul_add` of the AVX2
//! build is `@mulAdd` everywhere. Integer lanes wrap like the intrinsics do (`+%` and friends).

const std = @import("std");
const core = @import("../core.zig");
const pixmap = @import("pixmap.zig");

pub const Source = pixmap.Source;
pub const Target = pixmap.Target;

pub const F32x4 = @Vector(4, f32);
pub const F32x8 = @Vector(8, f32);
pub const I32x8 = @Vector(8, i32);
pub const U32x8 = @Vector(8, u32);
pub const I16x16 = @Vector(16, i16);
pub const U16x16 = @Vector(16, u16);
pub const U8x32 = @Vector(32, u8);

/// Eight premultiplied pixels, as bytes.
pub const Chunk = [32]u8;

const LN_2: f32 = 0.693147180559945309417232121458176568;

/// Shifts every lane left by the comptime amount `n`. Zig wants the amount as a vector too.
pub fn shl(v: anytype, comptime n: comptime_int) @TypeOf(v) {
    const Amount = std.math.Log2Int(@typeInfo(@TypeOf(v)).vector.child);
    return v << @as(@Vector(@typeInfo(@TypeOf(v)).vector.len, Amount), @splat(@as(Amount, n)));
}

/// Shifts every lane right by the comptime amount `n`, arithmetically for signed lanes.
pub fn shr(v: anytype, comptime n: comptime_int) @TypeOf(v) {
    const Amount = std.math.Log2Int(@typeInfo(@TypeOf(v)).vector.child);
    return v >> @as(@Vector(@typeInfo(@TypeOf(v)).vector.len, Amount), @splat(@as(Amount, n)));
}

/// Loads a chunk into a byte vector.
pub fn loadBytes(bytes: *const Chunk) U8x32 {
    return bytes.*;
}

/// Splats a scalar over the f32 lanes.
pub fn splat(v: f32) F32x8 {
    return @splat(v);
}

/// `max(x, c)` of Rust's `f32::max`, lane by lane.
pub fn maxS(x: F32x8, c: f32) F32x8 {
    return @max(x, @as(F32x8, @splat(c)));
}

/// `min(x, c)` of Rust's `f32::min`, lane by lane.
pub fn minS(x: F32x8, c: f32) F32x8 {
    return @min(x, @as(F32x8, @splat(c)));
}

/// The float to int conversion of the SIMD types: truncation, where NaN and anything out of
/// range become `i32::MIN` (the `cvttps` instruction).
pub fn cvtt(x: F32x8) I32x8 {
    var out: I32x8 = undefined;
    inline for (0..8) |i| {
        const v = x[i];
        out[i] = if (v > -2147483649.0 and v < 2147483648.0)
            @intFromFloat(@trunc(v))
        else
            std.math.minInt(i32);
    }
    return out;
}

/// Two-by-two-by-two lanes of the bytes of a row of pixels, with each byte in the 32-bit lane of
/// its pixel, so that the channels can be added without shuffles.
pub const Wide = struct {
    even: U16x16,
    odd: U16x16,

    pub fn load(bytes: *const Chunk) Wide {
        return fromPixels(loadBytes(bytes));
    }

    pub fn fromPixels(bytes: U8x32) Wide {
        const p: U16x16 = @bitCast(bytes);
        return .{
            .even = p & @as(U16x16, @splat(0xff)),
            .odd = shr(p, 8),
        };
    }

    pub fn pixels(self: Wide) U8x32 {
        return @bitCast(self.even | shl(self.odd, 8));
    }

    pub fn alpha(self: Wide) U16x16 {
        const odd: U32x8 = @bitCast(self.odd);
        return @bitCast(shr(odd, 16) | (odd & @as(U32x8, @splat(0xffff_0000))));
    }

    pub fn store(self: Wide, bytes: *Chunk) void {
        bytes.* = self.pixels();
    }
};

/// Applies `f` to the colors and alphas of the two inputs, the channel by channel. `f` gets
/// `ctx` first, then the source color, the source alpha, the backdrop color and the backdrop alpha.
pub fn combine(source: Wide, backdrop: Wide, ctx: anytype, comptime f: anytype) Wide {
    const source_alpha = source.alpha();
    const backdrop_alpha = backdrop.alpha();

    return .{
        .even = f(ctx, source.even, source_alpha, backdrop.even, backdrop_alpha),
        .odd = f(ctx, source.odd, source_alpha, backdrop.odd, backdrop_alpha),
    };
}

/// Exact for `x` up to 255².
pub fn div255(x: U16x16) U16x16 {
    const y = x +% @as(U16x16, @splat(128));
    return shr(y +% shr(y, 8), 8);
}

/// Source over, as `combine` takes it.
pub fn sourceOver(_: anytype, cs: U16x16, sa: U16x16, cb: U16x16, _: U16x16) U16x16 {
    const one: U16x16 = @splat(255);
    return cs +% div255(cb *% (one -% sa));
}

/// Iterates over the 32-byte chunks of an output, with the inputs' chunks at the same index.
/// The last, partial chunk is computed in a padded buffer and copied back by `next` when the
/// iteration ends, so every chunk has the full length.
pub fn ChunkIter(comptime N: usize) type {
    return struct {
        const Self = @This();

        pub const Item = struct {
            index: usize,
            inputs: [N]*const Chunk,
            output: *Chunk,
        };

        full_inputs: [N][]const Chunk,
        rest_inputs: [N][]const u8,
        padded_inputs: [N]Chunk,
        full_output: []Chunk,
        tail: []u8,
        padded_output: Chunk,
        index: usize,
        total: usize,

        /// `inputs[k]` is `null` for an input that is transparent everywhere.
        pub fn init(inputs: [N]?[]const u8, output: []u8) Self {
            const full_len = output.len / 32;
            const tail_len = output.len % 32;
            var self: Self = .{
                .full_inputs = undefined,
                .rest_inputs = undefined,
                .padded_inputs = std.mem.zeroes([N]Chunk),
                .full_output = @ptrCast(output[0 .. full_len * 32]),
                .tail = output[full_len * 32 ..],
                .padded_output = std.mem.zeroes([32]u8),
                .index = 0,
                .total = full_len + @intFromBool(tail_len != 0),
            };

            for (inputs, 0..) |input, k| {
                if (input) |bytes| {
                    const full = bytes.len / 32;
                    self.full_inputs[k] = @ptrCast(bytes[0 .. full * 32]);
                    self.rest_inputs[k] = bytes[full * 32 ..];
                } else {
                    self.full_inputs[k] = &.{};
                    self.rest_inputs[k] = &.{};
                }
            }

            if (tail_len != 0) {
                for (0..N) |k| {
                    @memcpy(self.padded_inputs[k][0..self.rest_inputs[k].len], self.rest_inputs[k]);
                }
                @memcpy(self.padded_output[0..tail_len], self.tail);
            }

            return self;
        }

        pub fn next(self: *Self) ?Item {
            if (self.index >= self.total) {
                if (self.tail.len != 0) {
                    @memcpy(self.tail, self.padded_output[0..self.tail.len]);
                    self.tail = self.tail[0..0];
                }
                return null;
            }

            const i = self.index;
            self.index += 1;

            var chunks: [N]*const Chunk = undefined;
            for (0..N) |k| {
                chunks[k] = if (i < self.full_inputs[k].len)
                    &self.full_inputs[k][i]
                else
                    &self.padded_inputs[k];
            }

            const output: *Chunk = if (i < self.full_output.len)
                &self.full_output[i]
            else
                &self.padded_output;

            return .{ .index = i, .inputs = chunks, .output = output };
        }
    };
}

/// The chunks of the pixels that a row of `inputs` and `dst` shares, segment by segment.
pub fn PixelChunks(comptime N: usize) type {
    return struct {
        const Self = @This();

        pub const Item = ChunkIter(N).Item;

        inputs: [N]Source,
        segments: pixmap.Segments,
        rects: [N]core.IntRect,
        chunks: ChunkIter(N),
        active: bool,

        pub fn init(inputs: [N]Source, dst: Target) Self {
            var rects: [N]core.IntRect = undefined;
            for (inputs, 0..) |input, k| rects[k] = input.rect();

            return .{
                .inputs = inputs,
                .segments = pixmap.Segments.init(dst, &.{}),
                .rects = rects,
                .chunks = undefined,
                .active = false,
            };
        }

        pub fn next(self: *Self) ?Item {
            while (true) {
                if (self.active) {
                    if (self.chunks.next()) |item| return item;
                    self.active = false;
                }

                const segment = self.nextSegment() orelse return null;
                var rows: [N]?[]const u8 = undefined;
                for (self.inputs, 0..) |input, k| {
                    rows[k] = input.row(segment.y, segment.x0, segment.x1);
                }
                self.chunks = ChunkIter(N).init(rows, segment.output);
                self.active = true;
            }
        }

        fn nextSegment(self: *Self) ?pixmap.Segment {
            // The segments only need the rectangles of the inputs, which `rects` keeps in place.
            self.segments.rects = &self.rects;
            return self.segments.next();
        }
    };
}

/// Unpacks the four 8-bit channels of each pixel of a chunk, as f32 in 0 to 255.
pub fn unpack(bytes: *const Chunk) [4]F32x8 {
    const pixels: U32x8 = @bitCast(loadBytes(bytes));
    const channel = struct {
        fn at(p: U32x8, comptime shift: u5) F32x8 {
            const v: U32x8 = shr(p, shift) & @as(U32x8, @splat(0xff));
            return @floatFromInt(@as(I32x8, @bitCast(v)));
        }
    }.at;

    return .{ channel(pixels, 0), channel(pixels, 8), channel(pixels, 16), channel(pixels, 24) };
}

/// Packs four f32 channels in 0 to 255 into the pixels of a chunk, rounding to nearest.
pub fn pack(channels: [4]F32x8, bytes: *Chunk) void {
    const half: F32x8 = @splat(0.5);
    const channel = struct {
        fn at(value: F32x8, comptime shift: u5) U32x8 {
            const rounded: U32x8 = @bitCast(cvtt(value + half));
            return shl(rounded, shift);
        }
    }.at;
    const r, const g, const b, const a = channels;
    const packed_pixels = channel(r, 0) | channel(g, 8) | channel(b, 16) | channel(a, 24);

    bytes.* = @bitCast(packed_pixels);
}

/// Divides the color channels by the alpha, which is kept in 0 to 255 scaled to 0 to 1.
pub fn unpremultiply(channels: [4]F32x8) [4]F32x8 {
    const r, const g, const b, const a = channels;
    const scale = @as(F32x8, @splat(1.0)) / maxS(a, 1.0);

    return .{ r * scale, g * scale, b * scale, a * @as(F32x8, @splat(1.0 / 255.0)) };
}

/// Multiplies the color channels by the alpha, clamped to 0 to 1 and scaled to 0 to 255.
pub fn premultiply(channels: [4]F32x8) [4]F32x8 {
    const r, const g, const b, const a = channels;
    const alpha = minS(maxS(a, 0.0), 1.0) * @as(F32x8, @splat(255.0));
    const color = struct {
        fn at(value: F32x8, scale: F32x8) F32x8 {
            return minS(maxS(value, 0.0), 1.0) * scale;
        }
    }.at;

    return .{ color(r, alpha), color(g, alpha), color(b, alpha), alpha };
}

/// `base` to the power of `exponent`, lane by lane, from `log2` and `exp2` (the Taylor series
/// of the spec's `pow`, not the libm one).
pub fn pow(base: F32x8, exponent: f32) F32x8 {
    // `0⁰` is 1, while `0 × log2(0)` would be NaN.
    if (exponent == 0.0) return splat(1.0);

    return exp2(log2(base) * @as(F32x8, @splat(exponent)));
}

/// Writes `x = m · 2^k` with `m` in [√½, √2), where `t = (m − 1) / (m + 1)` stays within ±0.172, so
/// that the series `log2(m) = 2 / ln 2 · (t + t³/3 + t⁵/5 + …)` is exact to about 1e-9 after `t⁹`.
fn log2(x: F32x8) F32x8 {
    const bits: I32x8 = @bitCast(x);
    const k = shr(bits -% @as(I32x8, @splat(0x3f35_04f3)), 23);
    const m: F32x8 = @bitCast(bits -% shl(k, 23));
    const one = splat(1.0);
    const t = (m - one) / (m + one);
    const t2 = t * t;
    const c = struct {
        fn at(n: f32) F32x8 {
            const denominator: f32 = n * LN_2;
            const numerator: f32 = 2.0;
            return splat(numerator / denominator);
        }
    }.at;

    var series = @mulAdd(F32x8, t2, c(9.0), c(7.0));
    series = @mulAdd(F32x8, t2, series, c(5.0));
    series = @mulAdd(F32x8, t2, series, c(3.0));
    series = @mulAdd(F32x8, t2, series, c(1.0));
    const log = @mulAdd(F32x8, t, series, @as(F32x8, @floatFromInt(k)));

    const positive = x > @as(F32x8, @splat(0.0));
    return @select(f32, positive, log, @as(F32x8, @splat(-std.math.inf(f32))));
}

/// Writes `x = n + f` with a whole `n` and `|f| ≤ ½`, and takes `2^f = e^(f ln 2)` from its Taylor
/// series, which is exact to about 1e-8 after the seventh power.
fn exp2(x_in: F32x8) F32x8 {
    const x = minS(maxS(x_in, -126.0), 126.0);
    const n = @round(x);
    const f = (x - n) * splat(LN_2);
    var series = splat(1.0);

    inline for (0..7) |i| {
        const k: f32 = @floatFromInt(7 - i);
        series = @mulAdd(F32x8, f * splat(1.0 / k), series, splat(1.0));
    }

    const biased: I32x8 = cvtt(n) +% @as(I32x8, @splat(127));
    const scale: F32x8 = @bitCast(shl(biased, 23));
    return series * scale;
}

test "pow matches f64" {
    const exponents = [_]f32{ -2.0, -1.0, 0.0, 0.25, 0.5, 1.0, 2.0, 7.5, 20.0, 128.0, 1000.0 };
    var bases: [4097 + 5]f32 = undefined;
    for (0..4097) |i| bases[i] = @as(f32, @floatFromInt(i)) / 4096.0;
    const extra = [_]f32{ 1e-30, 1e-10, 1.5, 3.0, 1e10 };
    @memcpy(bases[4097..], &extra);

    for (exponents) |exponent| {
        for (bases) |base| {
            const actual = pow(splat(base), exponent)[0];
            const expected: f64 = if (exponent == 0.0)
                1.0
            else
                std.math.pow(f64, @as(f64, base), @as(f64, exponent));
            const err = @abs(@as(f64, actual) - expected);

            const tolerance = 2e-5 * @max(expected, 1.0 / 255.0);
            const huge = expected > 1e30 and actual > 1e30;
            if (!(err <= tolerance or huge)) {
                std.debug.print("{d}^{d}: got {d}, expected {d}\n", .{ base, exponent, actual, expected });
                return error.TestUnexpectedResult;
            }
        }
    }
}
