//! Port of filtra_kernels/src/blur.rs: `feGaussianBlur` and `blur()`.
//!
//! The blur is decimated (see `core.Blur`): halving and doubling passes with [1, 3, 3, 1] / 8 and
//! [1, 3] / 4, and a small Gaussian on the coarsest image. Each pass works on 16-bit fixed point
//! rows, horizontally first, then vertically into the 8-bit result.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("../core.zig");
const simd = @import("simd.zig");
const shl = simd.shl;
const pixmap = @import("pixmap.zig");
const mul_q15 = @import("mul_q15.zig");
const offset_kernel = @import("offset.zig");
const flood_kernel = @import("flood.zig");

const Span = core.Span;
const U16x16 = simd.U16x16;
const U8x32 = simd.U8x32;
const U32x8 = simd.U32x8;
const I16x16 = simd.I16x16;
const Source = simd.Source;
const Target = simd.Target;
const Wide = simd.Wide;

const CHUNK = 8;
/// Transparent pixels on each side of every row of an intermediate image.
const PAD = 32;
const MAX_TAPS = 13;
/// The fractional bits of a horizontal Gaussian, which leave room for the sum of two of them.
const GAUSS_FRACTION = 6;

/// `feGaussianBlur` and `blur()`, with the standard deviations in pixels.
pub fn gaussianBlur(arena: Allocator, src: Source, dst: Target, std_dev: [2]f32) Allocator.Error!void {
    const blur = try core.Blur.init(arena, std_dev, src.rect(), dst.rect());

    switch (blur) {
        .unchanged => offset_kernel.offset(src, dst, .{ 0, 0 }),
        .transparent => flood_kernel.flood(dst, .{ 0, 0, 0, 0 }),
        .decimated => |d| try decimated(arena, src, dst, d.passes, d.weights),
    }
}

/// A kernel operation of one axis of a pass: the decimation's operation, with the weights of a
/// Gaussian.
const Op = union(enum) {
    copy,
    /// [1, 3, 3, 1] / 8 to every other pixel.
    halve,
    /// [1, 3] / 4 and [3, 1] / 4 between the pixels.
    double,
    /// Symmetric weights in 15-bit fixed point, from the centre outwards.
    gauss: []const u16,

    /// The fractional bits of the horizontal result.
    fn fraction(self: Op) u32 {
        return switch (self) {
            .copy => 0,
            .halve => 3,
            .double => 2,
            .gauss => GAUSS_FRACTION,
        };
    }

    /// The first input row and the number of rows that output row `y` reads.
    fn rows(self: Op, y: i64) struct { top: i64, count: usize } {
        return switch (self) {
            .copy => .{ .top = y, .count = 1 },
            .halve => .{ .top = 2 * y - 1, .count = 4 },
            .double => .{ .top = @divFloor(y, 2) - 1, .count = 3 },
            .gauss => |weights| .{
                .top = y - (@as(i64, @intCast(weights.len)) - 1),
                .count = 2 * weights.len - 1,
            },
        };
    }

    /// The input columns that the outputs from `x0` to `x1` read.
    fn reads(self: Op, x0: i64, x1: i64) Span {
        return switch (self) {
            .copy => .{ .start = x0, .end = x1 },
            .halve => (Span{ .start = x0, .end = x1 }).doubled(),
            .double => .{ .start = @divTrunc(x0, 2) - 1, .end = @divTrunc(x1, 2) + 1 },
            .gauss => |weights| (Span{ .start = x0, .end = x1 }).grow(@as(i64, @intCast(weights.len)) - 1),
        };
    }
};

/// The operations of a pass along x and y, with the weights of the blur's axes.
fn opsOf(pass: core.Pass, weights: [2][]const u16) [2]Op {
    var out: [2]Op = undefined;
    for (0..2) |axis| {
        out[axis] = switch (pass.ops[axis]) {
            .copy => .copy,
            .halve => .halve,
            .double => .double,
            .gauss => .{ .gauss = weights[axis] },
        };
    }
    return out;
}

/// Input and output may overlap only when there is an intermediate plane.
pub fn decimated(arena: Allocator, src: Source, dst: Target, passes: []const core.Pass, weights: [2][]const u16) Allocator.Error!void {
    const last = passes[passes.len - 1];
    var current: ?Plane = null;
    // Only the image a pass reads and the one it writes are alive at a time, so the memory of the
    // image before goes to the next one.
    var spare: std.ArrayList(u8) = .empty;

    for (passes[0 .. passes.len - 1]) |pass| {
        var plane = try Plane.init(arena, pass.spans, spare);
        spare = .empty;
        const input: Input = if (current) |*previous| .{ .plane = previous } else .{ .source = src };
        try fillPlane(arena, input, opsOf(pass, weights), &plane);

        if (current) |previous| spare = previous.data;
        current = plane;
    }

    const input: Input = if (current) |*previous| .{ .plane = previous } else .{ .source = src };
    try fillTarget(arena, input, opsOf(last, weights), last.spans, dst);
}

/// What a pass reads: the source, or the intermediate image of the pass before.
const Input = union(enum) {
    source: Source,
    plane: *const Plane,
};

/// An intermediate image on `x` × `y` with transparent padding.
const Plane = struct {
    x: Span,
    y: Span,
    stride: usize,
    data: std.ArrayList(u8),

    fn init(arena: Allocator, spans: [2]Span, data_in: std.ArrayList(u8)) Allocator.Error!Plane {
        var data = data_in;
        const stride = (spans[0].len() + 2 * PAD) * 4;
        const rows = spans[1].len();

        try data.ensureTotalCapacityPrecise(arena, stride * rows);
        data.items.len = stride * rows;

        // Only the padding is cleared, as a pass writes every pixel in between.
        for (0..rows) |line| {
            const bytes = data.items[line * stride ..][0..stride];
            @memset(bytes[0 .. PAD * 4], 0);
            @memset(bytes[stride - PAD * 4 ..], 0);
        }

        return .{ .x = spans[0], .y = spans[1], .stride = stride, .data = data };
    }

    /// The padded row `y`, and the column of its first pixel.
    fn row(self: *const Plane, y: i64) ?RowRef {
        if (!self.y.contains(y)) return null;

        const start = @as(usize, @intCast(y - self.y.start)) * self.stride;
        return .{
            .bytes = self.data.items[start..][0..self.stride],
            .origin = self.x.start - PAD,
        };
    }

    fn rowMut(self: *Plane, y: i64) []u8 {
        const start = @as(usize, @intCast(y - self.y.start)) * self.stride + PAD * 4;
        return self.data.items[start..][0 .. self.x.len() * 4];
    }
};

/// Bytes of a row, and the column of their first pixel.
const RowRef = struct {
    bytes: []const u8,
    origin: i64,
};

fn fillPlane(arena: Allocator, input: Input, ops: [2]Op, plane: *Plane) Allocator.Error!void {
    var pass = try Pass.init(arena, input, ops, plane.x);

    var y = plane.y.start;
    while (y < plane.y.end) : (y += 1) {
        pass.row(y, plane.rowMut(y));
    }
}

fn fillTarget(arena: Allocator, input: Input, ops: [2]Op, spans: [2]Span, dst: Target) Allocator.Error!void {
    const rect = dst.rect();
    var pass = try Pass.init(arena, input, ops, spans[0]);
    const start: usize = @intCast((spans[0].start - @as(i64, rect.x0)) * 4);
    const end: usize = @intCast((spans[0].end - @as(i64, rect.x0)) * 4);

    var rows = dst.rowsMut();
    while (rows.next()) |r| {
        const row_y: i64 = r.y;

        if (!spans[1].contains(row_y)) {
            @memset(r.row, 0);
            continue;
        }

        @memset(r.row[0..start], 0);
        pass.row(row_y, r.row[start..end]);
        @memset(r.row[end..], 0);
    }
}

/// One pass: a horizontal step into 16-bit rows, then a vertical step that combines them.
const Pass = struct {
    input: Input,
    ops: [2]Op,
    x: Span,
    /// The column of the first horizontal result.
    first: i64,
    /// The input columns that the horizontal step reads.
    reads: Span,
    /// A source row over `reads`, which may reach outside of it.
    padded: []u8,
    /// Horizontal results in a ring, with the input row each one holds.
    ring: [][][32]u16,
    held: []?i64,
    /// The vertical result of the chunks that don't fit the output whole.
    staging: [][32]u8,

    fn init(arena: Allocator, input: Input, ops: [2]Op, x: Span) Allocator.Error!Pass {
        // Doubling makes two outputs, an even and an odd one, per input pixel.
        const doubling = switch (ops[0]) {
            .double => true,
            else => false,
        };
        const first: i64 = if (doubling) @divFloor(x.start, 2) * 2 else x.start;
        const group: usize = if (doubling) 2 else 1;
        const per_group = group * CHUNK;
        const span_len: usize = @intCast(@max(x.end - first, 0));
        const groups = (span_len + per_group - 1) / per_group;
        const chunks = groups * group;
        const ring_len = ops[1].rows(0).count;

        const reads = ops[0].reads(first, first + @as(i64, @intCast(chunks * CHUNK)));
        const padded: []u8 = switch (input) {
            .plane => &.{},
            .source => blk: {
                const bytes = try arena.alloc(u8, reads.len() * 4);
                @memset(bytes, 0);
                break :blk bytes;
            },
        };

        const ring = try arena.alloc([][32]u16, ring_len);
        for (ring) |*slot| {
            slot.* = try arena.alloc([32]u16, chunks);
            @memset(slot.*, std.mem.zeroes([32]u16));
        }
        const held = try arena.alloc(?i64, ring_len);
        @memset(held, null);
        const staging = try arena.alloc([32]u8, chunks);
        @memset(staging, std.mem.zeroes([32]u8));

        return .{
            .input = input,
            .ops = ops,
            .x = x,
            .first = first,
            .reads = reads,
            .padded = padded,
            .ring = ring,
            .held = held,
            .staging = staging,
        };
    }

    /// Computes output row `y` into `out`, which is the columns of the pass from `x`.
    fn row(self: *Pass, y: i64, out: []u8) void {
        const vertical_rows = self.ops[1].rows(y);
        var slots = std.mem.zeroes([MAX_TAPS]usize);

        for (0..vertical_rows.count) |i| {
            slots[i] = self.horizontal(vertical_rows.top + @as(i64, @intCast(i)));
        }

        const odd = @mod(y, 2) == 1;
        const fraction = self.ops[0].fraction();
        const chunks = self.staging.len;
        // The vertical step writes the chunks that line up with `out` straight into it, and the
        // rest into `staging`.
        const skip: usize = @intCast((self.x.start - self.first) * 4);
        const whole: usize = if (skip == 0) out.len / 32 else 0;
        const direct: [][32]u8 = if (skip == 0)
            std.mem.bytesAsSlice([32]u8, out[0 .. whole * 32])
        else
            &.{};

        self.runVertical(&slots, vertical_rows.count, 0, whole, odd, fraction, direct);
        self.runVertical(&slots, vertical_rows.count, whole, chunks, odd, fraction, self.staging[0 .. chunks - whole]);

        const rest = out[whole * 32 ..];
        const staged = std.mem.sliceAsBytes(self.staging);
        @memcpy(rest, staged[skip..][0..rest.len]);
    }

    fn runVertical(
        self: *Pass,
        slots: []const usize,
        count: usize,
        range_start: usize,
        range_end: usize,
        odd: bool,
        fraction: u32,
        target: [][32]u8,
    ) void {
        var rows: [MAX_TAPS][]const [32]u16 = undefined;
        for (0..MAX_TAPS) |i| {
            rows[i] = if (i < count) self.ring[slots[i]][range_start..range_end] else &.{};
        }

        vertical(self.ops[1], fraction, rows[0..count], odd, target);
    }

    /// The ring slot that holds the horizontal result of input row `y`.
    fn horizontal(self: *Pass, y: i64) usize {
        const slot: usize = @intCast(@mod(y, @as(i64, @intCast(self.ring.len))));

        if (self.held[slot]) |held_row| {
            if (held_row == y) return slot;
        }

        const row_ref: ?RowRef = switch (self.input) {
            .plane => |plane| plane.row(y),
            .source => |src| if (src.rect().y0 <= y and y < src.rect().y1) blk: {
                src.copyRow(y, self.reads.start, self.padded);
                break :blk .{ .bytes = self.padded, .origin = self.reads.start };
            } else null,
        };

        horizontalStep(self.ops[0], row_ref, self.first, self.ring[slot]);
        self.held[slot] = y;

        return slot;
    }
};

/// The horizontal step for the chunks of `out` from column `first`, each an even and an odd
/// `Wide` half.
fn horizontalStep(op: Op, row_ref: ?RowRef, first: i64, out: [][32]u16) void {
    const r = row_ref orelse {
        for (out) |*chunk| chunk.* = std.mem.zeroes([32]u16);
        return;
    };

    // Every chunk reads a fixed window of the row at fixed offsets, which needs no bounds checks.
    const reads = op.reads(first, first + @as(i64, @intCast(out.len * CHUNK)));
    const from: usize = @intCast((reads.start - r.origin) * 4);
    const to: usize = @intCast((reads.end - r.origin) * 4);
    const bytes = r.bytes[from..to];

    switch (op) {
        .copy => {
            const n = @min(out.len, bytes.len / (CHUNK * 4));
            for (0..n) |i| {
                storeWide(&out[i], Wide.fromPixels(bytes[i * CHUNK * 4 ..][0..32].*));
            }
        },
        .halve => {
            var i: usize = 0;
            while (i < out.len) : (i += 1) {
                const start = i * 2 * CHUNK * 4;
                if (start + (2 * CHUNK + 2) * 4 > bytes.len) break;
                const window = bytes[start..][0 .. (2 * CHUNK + 2) * 4];

                const before_even = deinterleave(pixelsAt(window, 0), pixelsAt(window, CHUNK));
                const odd_after = deinterleave(pixelsAt(window, 2), pixelsAt(window, CHUNK + 2));
                const before = Wide.fromPixels(@bitCast(before_even[0]));
                const even = Wide.fromPixels(@bitCast(before_even[1]));
                const odd = Wide.fromPixels(@bitCast(odd_after[0]));
                const after = Wide.fromPixels(@bitCast(odd_after[1]));

                storeWide(&out[i], .{
                    .even = taps(before.even, even.even, odd.even, after.even),
                    .odd = taps(before.odd, even.odd, odd.odd, after.odd),
                });
            }
        },
        .double => {
            const pairs = out.len / 2;
            var p: usize = 0;
            while (p < pairs) : (p += 1) {
                const start = p * CHUNK * 4;
                if (start + (CHUNK + 2) * 4 > bytes.len) break;
                const window = bytes[start..][0 .. (CHUNK + 2) * 4];

                const left = Wide.fromPixels(window[0..32].*);
                const centre = Wide.fromPixels(window[4..][0..32].*);
                const right = Wide.fromPixels(window[8..][0..32].*);

                const even_halves = doubleHalf(left.even, centre.even, right.even);
                const odd_halves = doubleHalf(left.odd, centre.odd, right.odd);

                storeWide(&out[2 * p], .{ .even = even_halves[0], .odd = odd_halves[0] });
                storeWide(&out[2 * p + 1], .{ .even = even_halves[1], .odd = odd_halves[1] });
            }
        },
        .gauss => |weights| gaussHorizontal(weights.len - 1, weights, bytes, out),
    }
}

/// The pixels of a window from pixel `index`, as 32-bit lanes.
fn pixelsAt(window: []const u8, index: usize) U32x8 {
    const bytes: *const [32]u8 = window[index * 4 ..][0..32];
    return @bitCast(simd.loadBytes(bytes));
}

/// The even and the odd lanes of `a` and `b`, which are the two halves of an interleaved pair.
fn deinterleave(a: U32x8, b: U32x8) [2]U32x8 {
    const even_mask: @Vector(8, i32) = .{ 0, 2, 4, 6, -1, -3, -5, -7 };
    const odd_mask: @Vector(8, i32) = .{ 1, 3, 5, 7, -2, -4, -6, -8 };
    return .{ @shuffle(u32, a, b, even_mask), @shuffle(u32, a, b, odd_mask) };
}

/// The `a + d + 3 (b + c)` of the halving filter, with wrapping arithmetic.
fn taps(a: U16x16, b: U16x16, c: U16x16, d: U16x16) U16x16 {
    return a +% d +% times3(b +% c);
}

/// The two halves of the doubling filter for one channel: the interleaved outputs for each pair.
fn doubleHalf(left: U16x16, centre_in: U16x16, right: U16x16) [2]U16x16 {
    const centre = times3(centre_in);
    const even: U32x8 = @bitCast(left +% centre);
    const odd: U32x8 = @bitCast(right +% centre);
    const joined = std.simd.interlace(.{ even, odd });
    const low: U32x8 = std.simd.extract(joined, 0, 8);
    const high: U32x8 = std.simd.extract(joined, 8, 8);

    return .{ @bitCast(low), @bitCast(high) };
}

/// The horizontal Gaussian of radius `r` for the chunks of `out`, from `row` starting `r` pixels
/// before the first output.
fn gaussHorizontal(r: usize, weights: []const u16, row: []const u8, out: [][32]u16) void {
    const fixed = fixedWeights(weights);
    const window_len = (CHUNK + 2 * r) * 4;

    var i: usize = 0;
    while (i < out.len) : (i += 1) {
        const start = i * CHUNK * 4;
        if (start + window_len > row.len) break;
        const window = row[start..][0..window_len];

        const wide = struct {
            fn at(bytes: []const u8, pixel: usize) Wide {
                return Wide.fromPixels(bytes[pixel * 4 ..][0..32].*);
            }
        }.at;

        // Every product is rounded, so the pixels get fractional bits first to keep that small.
        const centre = wide(window, r);
        var even = weighted(shl(centre.even, GAUSS_FRACTION), fixed[0]);
        var odd = weighted(shl(centre.odd, GAUSS_FRACTION), fixed[0]);

        for (1..r + 1) |k| {
            const a = wide(window, r + k);
            const b = wide(window, r - k);
            even +%= weighted(shl(a.even +% b.even, GAUSS_FRACTION), fixed[k]);
            odd +%= weighted(shl(a.odd +% b.odd, GAUSS_FRACTION), fixed[k]);
        }

        storeWide(&out[i], .{ .even = even, .odd = odd });
    }
}

/// The vertical step into the chunks of `out`, from horizontal results with `fraction` fractional
/// bits.
fn vertical(op: Op, fraction: u32, rows: [][]const [32]u16, odd: bool, out: [][32]u8) void {
    switch (op) {
        .copy => {
            const n = @min(out.len, rows[0].len);
            for (0..n) |i| {
                const halves = evenOdd(&rows[0][i]);
                storeChunk(&out[i], roundBits(halves[0], fraction), roundBits(halves[1], fraction));
            }
        },
        .halve => {
            const n = @min(@min(out.len, rows[0].len), @min(rows[1].len, @min(rows[2].len, rows[3].len)));
            for (0..n) |i| {
                const a = evenOdd(&rows[0][i]);
                const b = evenOdd(&rows[1][i]);
                const c = evenOdd(&rows[2][i]);
                const d = evenOdd(&rows[3][i]);
                storeChunk(&out[i], tapRounded(a[0], b[0], c[0], d[0], fraction + 3), tapRounded(a[1], b[1], c[1], d[1], fraction + 3));
            }
        },
        .double => {
            // An even row is a quarter of the row above and three quarters of the one below
            // it, an odd row three quarters of that one and a quarter of the next.
            const outer = if (odd) rows[2] else rows[0];
            const inner = rows[1];
            const n = @min(out.len, @min(outer.len, inner.len));
            for (0..n) |i| {
                const a = evenOdd(&outer[i]);
                const b = evenOdd(&inner[i]);
                storeChunk(&out[i], pairRounded(a[0], b[0], fraction + 2), pairRounded(a[1], b[1], fraction + 2));
            }
        },
        .gauss => |weights| gaussVertical(weights.len - 1, weights, fraction, rows, out),
    }
}

/// The vertical Gaussian of radius `r` into the chunks of `out`, from the `2r + 1` rows around it.
fn gaussVertical(r: usize, weights: []const u16, fraction: u32, rows: [][]const [32]u16, out: [][32]u8) void {
    const fixed = fixedWeights(weights);
    const scale: u4 = @intCast(GAUSS_FRACTION - fraction);
    const len = out.len;

    // Rows of exactly the output length let the compiler drop the bounds checks.
    const centre = rows[r][0..len];
    var above: [MAX_TAPS / 2][]const [32]u16 = undefined;
    var below: [MAX_TAPS / 2][]const [32]u16 = undefined;
    for (0..MAX_TAPS / 2) |i| {
        above[i] = if (i < r) rows[r - 1 - i][0..len] else &.{};
        below[i] = if (i < r) rows[r + 1 + i][0..len] else &.{};
    }

    for (0..len) |chunk| {
        var halves: [2]U16x16 = undefined;
        for (0..2) |half| {
            var sum = weighted(loadHalf(&centre[chunk], half) << @as(@Vector(16, u4), @splat(scale)), fixed[0]);

            for (0..r) |i| {
                const pair = loadHalf(&above[i][chunk], half) +% loadHalf(&below[i][chunk], half);
                sum +%= weighted(pair << @as(@Vector(16, u4), @splat(scale)), fixed[i + 1]);
            }

            halves[half] = roundBits(sum, GAUSS_FRACTION);
        }

        storeChunk(&out[chunk], halves[0], halves[1]);
    }
}

/// The 16 lanes of one half of a row chunk.
fn loadHalf(chunk: *const [32]u16, half: usize) U16x16 {
    return chunk[half * 16 ..][0..16].*;
}

/// The even and the odd halves of a row chunk.
fn evenOdd(chunk: *const [32]u16) [2]U16x16 {
    return .{ loadHalf(chunk, 0), loadHalf(chunk, 1) };
}

/// The horizontal filter of two taps and the vertical one, rounded to `bits` fractional bits.
fn tapRounded(a: U16x16, b: U16x16, c: U16x16, d: U16x16, bits: u32) U16x16 {
    return roundBits(a +% d +% times3(b +% c), bits);
}

/// The `a + 3 b` of the doubling filter, rounded to `bits` fractional bits.
fn pairRounded(a: U16x16, b: U16x16, bits: u32) U16x16 {
    return roundBits(a +% times3(b), bits);
}

/// The weights from the centre outwards in an array of the largest size, padded with zeros.
fn fixedWeights(weights: []const u16) [MAX_TAPS / 2 + 1]u16 {
    var out: [MAX_TAPS / 2 + 1]u16 = undefined;
    for (&out, 0..) |*slot, i| slot.* = if (i < weights.len) weights[i] else 0;
    return out;
}

/// `v` times the Q15 `weight`, rounded.
fn weighted(v: U16x16, weight: u16) U16x16 {
    const as_signed: I16x16 = @bitCast(v);
    const weight_vector: I16x16 = @splat(@as(i16, @bitCast(weight)));
    return @bitCast(mul_q15.mulQ15(as_signed, weight_vector));
}

fn storeWide(out: *[32]u16, wide: Wide) void {
    out[0..16].* = wide.even;
    out[16..32].* = wide.odd;
}

fn storeChunk(out: *[32]u8, even: U16x16, odd: U16x16) void {
    (Wide{ .even = even, .odd = odd }).store(out);
}

fn times3(v: U16x16) U16x16 {
    return v +% shl(v, 1);
}

/// Shifts `v` right by `bits` with rounding to nearest.
fn roundBits(v: U16x16, bits: u32) U16x16 {
    const shift: u4 = @intCast(bits);
    const half: u16 = (@as(u16, 1) << shift) >> 1;
    return (v +% @as(U16x16, @splat(half))) >> @as(@Vector(16, u4), @splat(shift));
}
