//! Port of filtra_kernels/src/convolve_matrix.rs: `feConvolveMatrix`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("../core.zig");
const types = @import("../types.zig");
const simd = @import("simd.zig");
const pixmap = @import("pixmap.zig");

const F32x8 = simd.F32x8;
const Source = simd.Source;
const Target = simd.Target;
const IntRect = core.IntRect;

/// `feConvolveMatrix`, in pixels.
pub fn convolveMatrix(arena: Allocator, src: Source, dst: Target, convolution: *const core.Convolution) Allocator.Error!void {
    const columns = convolution.size[0];
    const rows = convolution.size[1];
    const target_x = convolution.target[0];
    const target_y = convolution.target[1];

    if (@as(u64, convolution.weights.len) != @as(u64, columns) * @as(u64, rows)) {
        @panic("the number of weights doesn't match the size");
    }
    if (!(target_x < columns and target_y < rows)) {
        @panic("the target is outside the weights");
    }

    try convolveMatrixInner(arena, src, dst, convolution);
}

fn convolveMatrixInner(arena: Allocator, src: Source, dst: Target, convolution: *const core.Convolution) Allocator.Error!void {
    const rect = dst.rect();

    if (rect.isEmpty()) return;

    // The rows of the input that the weights cover, extended by the edge mode, are kept as
    // channel planes of `f32` in a ring with one slot per row of weights. Each chunk of 8 output
    // pixels then sums its weighted neighbors in registers.
    const columns: usize = convolution.size[0];
    const rows: usize = convolution.size[1];
    const height: usize = rect.height();
    const input = ExtendedRows.init(rect, convolution);
    const slot_len = 4 * input.stride;
    const cache = try arena.alloc(f32, rows * slot_len);
    @memset(cache, 0);
    const held = try arena.alloc(?usize, rows);
    @memset(held, null);
    const preserve_alpha = convolution.preserve_alpha;
    const channels: usize = if (preserve_alpha) 3 else 4;
    const bias = simd.splat(convolution.bias);
    const slots = try arena.alloc(usize, rows);
    @memset(slots, 0);
    // Rows are converted in whole chunks, so the pixels past the width stay transparent.
    const pixels = try arena.alloc(u8, (input.width + 7) / 8 * 8 * 4);
    @memset(pixels, 0);

    var rows_iter = dst.rowsMut();
    var y: usize = 0;
    while (rows_iter.next()) |r| : (y += 1) {
        for (slots, 0..) |*slot, i| {
            const row = y + i;
            const input_row = extend(@as(i64, @intCast(row)) - @as(i64, convolution.target[1]), height, convolution.edge_mode);
            const index = row % rows;

            if (held[index] != input_row) {
                const planes = cache[index * slot_len ..][0..slot_len];
                input.fill(src, input_row, pixels, planes, preserve_alpha);
                held[index] = input_row;
            }

            slot.* = index * slot_len;
        }

        const center = slots[convolution.target[1]] + 3 * input.stride + input.target_x;

        var out_chunks: simd.ChunkIter(0) = .init(.{}, r.row);
        while (out_chunks.next()) |item| {
            const x = 8 * item.index;
            var sums = std.mem.zeroes([4]F32x8);

            for (slots, 0..) |slot, weight_row| {
                const weights = convolution.weights[weight_row * columns ..][0..columns];

                // Slicing each plane once per row of weights leaves one bounds check per weight
                // instead of one per load.
                var windows: [4][]const f32 = undefined;
                for (0..4) |channel| {
                    windows[channel] = cache[slot + channel * input.stride + x ..][0 .. columns + 7];
                }

                for (weights, 0..) |weight, j| {
                    if (weight == 0.0) continue;

                    const weight_vector = simd.splat(weight);
                    for (0..channels) |channel| {
                        const window: F32x8 = windows[channel][j..][0..8].*;
                        sums[channel] = @mulAdd(F32x8, window, weight_vector, sums[channel]);
                    }
                }
            }

            const out_pixels: [4]F32x8 = if (preserve_alpha) blk: {
                const alpha: F32x8 = cache[center + x ..][0..8].*;
                break :blk simd.premultiply(.{
                    sums[0] + bias,
                    sums[1] + bias,
                    sums[2] + bias,
                    alpha,
                });
            } else blk: {
                const alpha = simd.minS(simd.maxS(sums[3] + bias, 0.0), 1.0);
                const scaled_bias = bias * alpha;
                const color = struct {
                    fn at(sum: F32x8, b: F32x8, a: F32x8) F32x8 {
                        return @min(@max(sum + b, @as(F32x8, @splat(0.0))), a) * @as(F32x8, @splat(255.0));
                    }
                }.at;

                break :blk .{
                    color(sums[0], scaled_bias, alpha),
                    color(sums[1], scaled_bias, alpha),
                    color(sums[2], scaled_bias, alpha),
                    alpha * @as(F32x8, @splat(255.0)),
                };
            };

            simd.pack(out_pixels, item.output);
        }
    }
}

/// The input rows of a convolution, with the edge mode applied, as channel planes.
const ExtendedRows = struct {
    rect: IntRect,
    width: usize,
    extended: usize,
    /// Leaves room for reading a full chunk past the last pixel.
    stride: usize,
    target_x: usize,
    edge_mode: types.EdgeMode,

    fn init(rect: IntRect, convolution: *const core.Convolution) ExtendedRows {
        const width: usize = rect.width();
        const extended = width + convolution.size[0] - 1;

        return .{
            .rect = rect,
            .width = width,
            .extended = extended,
            .stride = extended + 8,
            .target_x = convolution.target[0],
            .edge_mode = convolution.edge_mode,
        };
    }

    /// Fills the planes of one input row (`null` for a row outside of the edge mode's reach).
    fn fill(self: ExtendedRows, src: Source, row: ?usize, pixels: []u8, planes: []f32, preserve_alpha: bool) void {
        @memset(planes, 0);

        const r = row orelse return;

        const y = @as(i64, self.rect.y0) + @as(i64, @intCast(r));
        src.copyRow(y, self.rect.x0, pixels[0 .. self.width * 4]);

        var k: usize = 0;
        while (k * 32 < pixels.len) : (k += 1) {
            const start = self.target_x + 8 * k;
            const channels = simd.unpack(pixels[k * 32 ..][0..32]);
            const values: [4]F32x8 = if (preserve_alpha)
                simd.unpremultiply(channels)
            else blk: {
                const scale = simd.splat(1.0 / 255.0);
                break :blk .{
                    channels[0] * scale,
                    channels[1] * scale,
                    channels[2] * scale,
                    channels[3] * scale,
                };
            };

            for (values, 0..) |value, channel| {
                const lanes: [8]f32 = value;
                @memcpy(planes[channel * self.stride + start ..][0..8], &lanes);
            }
        }

        for (0..self.extended) |column| {
            if (column >= self.target_x and column < self.target_x + self.width) continue;

            const x = @as(i64, @intCast(column)) - @as(i64, @intCast(self.target_x));
            const xx = extend(x, self.width, self.edge_mode) orelse continue;

            for (0..4) |channel| {
                const plane = planes[channel * self.stride ..][0..self.stride];
                plane[column] = plane[self.target_x + xx];
            }
        }
    }
};

/// The index in a row of `len` pixels that `index` reads, after the edge mode; null for no pixel.
fn extend(index: i64, len: usize, edge_mode: types.EdgeMode) ?usize {
    const len_i: i64 = @intCast(len);

    if (index >= 0 and index < len_i) return @intCast(index);

    const wrapped: i64 = switch (edge_mode) {
        .duplicate => std.math.clamp(index, 0, len_i - 1),
        .wrap => @mod(index, len_i),
        .mirror => blk: {
            const reflected = @mod(index, 2 * len_i);
            break :blk if (reflected < len_i) reflected else 2 * len_i - 1 - reflected;
        },
        .none => return null,
    };

    return @intCast(wrapped);
}

test "extend reads the edges as each mode says" {
    try std.testing.expectEqual(@as(?usize, 0), extend(-1, 3, .duplicate));
    try std.testing.expectEqual(@as(?usize, 2), extend(-1, 3, .wrap));
    try std.testing.expectEqual(@as(?usize, 0), extend(-1, 3, .mirror));
    try std.testing.expectEqual(@as(?usize, 0), extend(5, 3, .mirror));
    try std.testing.expectEqual(@as(?usize, null), extend(-1, 3, .none));
}
