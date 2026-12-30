//! Port of filtra_kernels/src/lighting.rs: `feDiffuseLighting` and `feSpecularLighting`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("../core.zig");
const simd = @import("simd.zig");
const pixmap = @import("pixmap.zig");

const F32x8 = simd.F32x8;
const Source = simd.Source;
const Target = simd.Target;
const IntRect = core.IntRect;

/// `feDiffuseLighting` and `feSpecularLighting`.
pub fn lighting(arena: Allocator, src: Source, dst: Target, light: *const core.Lighting) Allocator.Error!void {
    const rect = dst.rect();

    if (rect.isEmpty()) return;

    const width: usize = rect.width();
    const height: usize = rect.height();
    // The rows above, at and below the current one, with a pixel of padding on each side and room
    // for reading a full chunk past the end.
    var rows: [3][]f32 = undefined;
    for (&rows) |*row| {
        row.* = try arena.alloc(f32, width + 10);
        @memset(row.*, 0);
    }
    var slopes: [2][]f32 = undefined;
    for (&slopes) |*slope| {
        slope.* = try arena.alloc(f32, width + 8);
        @memset(slope.*, 0);
    }
    const pixels = try arena.alloc(u8, width * 4);
    @memset(pixels, 0);

    alphaRow(src, rect, 0, pixels, rows[1]);

    if (height > 1) {
        alphaRow(src, rect, 1, pixels, rows[2]);
    }

    var rows_iter = dst.rowsMut();
    var y: usize = 0;
    while (rows_iter.next()) |r| : (y += 1) {
        if (y > 0) {
            // Rotate left by one, so that the centre row becomes the one above.
            const first = rows[0];
            rows[0] = rows[1];
            rows[1] = rows[2];
            rows[2] = first;

            if (y + 1 < height) {
                alphaRow(src, rect, y + 1, pixels, rows[2]);
            }
        }

        const above: ?[]const f32 = if (y > 0) rows[0] else null;
        const center: []const f32 = rows[1];
        const below: ?[]const f32 = if (y + 1 < height) rows[2] else null;
        gradient(above, center, below, width, slopes[0], slopes[1]);
        shade(light, rect, y, center, slopes[0], slopes[1], r.row);
    }
}

/// The horizontal and vertical slopes of the alpha, with the Sobel kernels of §9.10. At the edges,
/// the padding extrapolates each row linearly, which turns the central differences into the
/// one-sided ones of the spec, and missing rows drop out of the weights.
fn gradient(above_in: ?[]const f32, center: []const f32, below_in: ?[]const f32, width: usize, slope_x: []f32, slope_y: []f32) void {
    const above_weight: f32 = if (above_in != null) 1.0 else 0.0;
    const below_weight: f32 = if (below_in != null) 1.0 else 0.0;
    const rows_scale: f32 = 1.0 / (above_weight + 2.0 + below_weight);
    // A difference over one row instead of two counts twice.
    const span = above_weight + below_weight;
    const difference_scale: f32 = if (span > 0.0) 2.0 / span else 0.0;
    const above = above_in orelse center;
    const below = below_in orelse center;

    var x: usize = 0;
    while (x < width) : (x += 8) {
        const horizontal = struct {
            fn at(row: []const f32, start: usize) F32x8 {
                const right: F32x8 = row[start + 2 ..][0..8].*;
                const left: F32x8 = row[start..][0..8].*;
                return right - left;
            }
        }.at;
        const vertical = struct {
            fn at(a: []const f32, b: []const f32, start: usize, offset: usize, scale: f32) F32x8 {
                const lower: F32x8 = b[start + offset ..][0..8].*;
                const upper: F32x8 = a[start + offset ..][0..8].*;
                return (lower - upper) * simd.splat(scale);
            }
        }.at;

        const x_sum = horizontal(above, x) * simd.splat(above_weight) +
            horizontal(center, x) * simd.splat(2.0) +
            horizontal(below, x) * simd.splat(below_weight);
        const x_out: F32x8 = x_sum * simd.splat(rows_scale);
        slope_x[x..][0..8].* = x_out;

        const y_sum = vertical(above, below, x, 0, difference_scale) +
            vertical(above, below, x, 1, difference_scale) * simd.splat(2.0) +
            vertical(above, below, x, 2, difference_scale);
        const y_out: F32x8 = y_sum * simd.splat(0.25);
        slope_y[x..][0..8].* = y_out;
    }

    // The columns at the edges have a neighbor on one side only, which the vertical slopes weigh
    // by 2 and 1.
    const column_difference = struct {
        fn at(a: []const f32, b: []const f32, column: usize, scale: f32) f32 {
            return scale * (b[column + 1] - a[column + 1]);
        }
    }.at;

    if (width == 1) {
        slope_y[0] = column_difference(above, below, 0, difference_scale);
    } else {
        slope_y[0] = (2.0 * column_difference(above, below, 0, difference_scale) +
            column_difference(above, below, 1, difference_scale)) / 3.0;
        slope_y[width - 1] = (2.0 * column_difference(above, below, width - 1, difference_scale) +
            column_difference(above, below, width - 2, difference_scale)) / 3.0;
    }
}

/// The lit color of each pixel of one row, from its slopes and its alpha.
fn shade(
    light: *const core.Lighting,
    rect: IntRect,
    y: usize,
    alpha: []const f32,
    slope_x: []const f32,
    slope_y: []const f32,
    output: []u8,
) void {
    const scale_x = light.scale[0];
    const scale_y = light.scale[1];
    const surface_scale = light.surface_scale;
    // One pixel is `1 / scale` user units, which `dx` and `dy` of §9.10 are measured in.
    const normal_x = -surface_scale * scale_x;
    const normal_y = -surface_scale * scale_y;
    const lanes: F32x8 = .{ 0, 1, 2, 3, 4, 5, 6, 7 };
    // Each pixel is lit at its corner with the smallest user-space coordinates, which is the
    // right or bottom one where the scale is negative.
    const origin_x = light.origin[0] - (if (light.scale[0] < 0.0) @as(f32, 1.0) else 0.0);
    const origin_y = light.origin[1] - (if (light.scale[1] < 0.0) @as(f32, 1.0) else 0.0);
    const user_y = (@as(f32, @floatFromInt(rect.y0)) + @as(f32, @floatFromInt(y)) - origin_y) / scale_y;
    const red = light.color[0];
    const green = light.color[1];
    const blue = light.color[2];

    var chunks: simd.ChunkIter(0) = .init(.{}, output);
    while (chunks.next()) |item| {
        const x = 8 * item.index;
        const nx = slopeAt(slope_x, x) * simd.splat(normal_x);
        const ny = slopeAt(slope_y, x) * simd.splat(normal_y);
        const length = simd.splat(1.0) / @sqrt(@mulAdd(F32x8, nx, nx, @mulAdd(F32x8, ny, ny, simd.splat(1.0))));
        const normal = [3]F32x8{ nx * length, ny * length, length };
        const column = @as(f32, @floatFromInt(rect.x0)) + @as(f32, @floatFromInt(x));
        const user_x = (lanes + simd.splat(column - origin_x)) / simd.splat(scale_x);
        const alpha_here: F32x8 = alpha[x + 1 ..][0..8].*;
        const point = [3]F32x8{
            user_x,
            simd.splat(user_y),
            alpha_here * simd.splat(surface_scale),
        };

        const lit = litBy(light.light, point, scale_x, scale_y);
        const to_light = lit.to_light;
        const intensity = lit.intensity;
        const lx = to_light[0];
        const ly = to_light[1];
        const lz = to_light[2];
        const nz = normal[2];

        const pixels: [4]F32x8 = switch (light.reflection) {
            .diffuse => |d| blk: {
                const factor = @mulAdd(F32x8, normal[0], lx, @mulAdd(F32x8, normal[1], ly, nz * lz)) * intensity * simd.splat(d.constant);
                break :blk .{
                    channel(factor, red),
                    channel(factor, green),
                    channel(factor, blue),
                    simd.splat(255.0),
                };
            },
            .specular => |s| blk: {
                // The halfway vector between the light and the eye, which is at (0, 0, 1).
                const hz = lz + simd.splat(1.0);
                const half_length = simd.splat(1.0) / @sqrt(@mulAdd(F32x8, lx, lx, @mulAdd(F32x8, ly, ly, hz * hz)));
                const cosine = @mulAdd(F32x8, normal[0], lx, @mulAdd(F32x8, normal[1], ly, nz * hz)) * half_length;
                const factor = simd.pow(simd.maxS(cosine, 0.0), s.exponent) * intensity * simd.splat(s.constant);
                const r = specularChannel(factor, red);
                const g = specularChannel(factor, green);
                const b = specularChannel(factor, blue);
                const a = @max(@max(r, g), b);
                break :blk .{
                    r * simd.splat(255.0),
                    g * simd.splat(255.0),
                    b * simd.splat(255.0),
                    a * simd.splat(255.0),
                };
            },
        };

        simd.pack(pixels, item.output);
    }
}

fn slopeAt(slope: []const f32, x: usize) F32x8 {
    return slope[x..][0..8].*;
}

/// A diffuse color channel, in 0 to 255.
fn channel(factor: F32x8, color: f32) F32x8 {
    return @min(@max(factor * simd.splat(color), simd.splat(0.0)), simd.splat(1.0)) * simd.splat(255.0);
}

/// A specular color channel, in 0 to 1.
fn specularChannel(factor: F32x8, color: f32) F32x8 {
    return @min(@max(factor * simd.splat(color), simd.splat(0.0)), simd.splat(1.0));
}

const Lit = struct {
    to_light: [3]F32x8,
    intensity: F32x8,
};

/// The direction to the light from each point, and how much of the light reaches it.
fn litBy(light: core.Light, point: [3]F32x8, scale_x: f32, scale_y: f32) Lit {
    switch (light) {
        .distant => |d| return .{
            .to_light = .{ simd.splat(d.direction[0]), simd.splat(d.direction[1]), simd.splat(d.direction[2]) },
            .intensity = simd.splat(1.0),
        },
        .point => |p| {
            const towards_point = towards(p.position, point);
            return .{ .to_light = towards_point.direction, .intensity = simd.splat(1.0) };
        },
        .spot => |s| {
            const towards_point = towards(s.position, point);
            const to_light = towards_point.direction;
            const sx = s.direction[0];
            const sy = s.direction[1];
            const sz = s.direction[2];
            // The cosine of the angle between the light's axis and the surface point.
            const cosine = -(to_light[0] * simd.splat(sx) + to_light[1] * simd.splat(sy) + to_light[2] * simd.splat(sz));
            const lit = @select(f32, cosine > simd.splat(0.0), simd.pow(cosine, s.exponent), simd.splat(0.0));
            const intensity = if (s.cone) |limit| blk: {
                // Anti-aliases the edge of the cone over one pixel, with the change of the
                // cosine across a pixel from its derivatives along x and y, which are
                // `(S + cosine · L) / distance`.
                const inverse_distance = towards_point.inverse;
                const dx = @mulAdd(F32x8, cosine, to_light[0], simd.splat(sx)) * inverse_distance * simd.splat(1.0 / scale_x);
                const dy = @mulAdd(F32x8, cosine, to_light[1], simd.splat(sy)) * inverse_distance * simd.splat(1.0 / scale_y);
                const change = @sqrt(@mulAdd(F32x8, dx, dx, dy * dy));
                const coverage = simd.minS(simd.maxS((cosine - simd.splat(limit)) / change + simd.splat(0.5), 0.0), 1.0);
                break :blk lit * coverage;
            } else lit;

            return .{ .to_light = to_light, .intensity = intensity };
        },
    }
}

const Towards = struct {
    direction: [3]F32x8,
    inverse: F32x8,
};

/// The unit vector from each point to `position`, and the inverse of its length.
fn towards(position: [3]f32, point: [3]F32x8) Towards {
    const dx = simd.splat(position[0]) - point[0];
    const dy = simd.splat(position[1]) - point[1];
    const dz = simd.splat(position[2]) - point[2];
    const distance = @sqrt(@mulAdd(F32x8, dx, dx, @mulAdd(F32x8, dy, dy, dz * dz)));
    const inverse = simd.splat(1.0) / distance;

    return .{
        .direction = .{ dx * inverse, dy * inverse, dz * inverse },
        .inverse = inverse,
    };
}

/// The alpha of row `y` into `row`, with one pixel of padding each side, extrapolated linearly.
fn alphaRow(src: Source, rect: IntRect, y: usize, pixels: []u8, row: []f32) void {
    src.copyRow(@as(i64, rect.y0) + @as(i64, @intCast(y)), rect.x0, pixels);

    const width: usize = rect.width();
    for (0..width) |i| {
        row[1 + i] = @as(f32, @floatFromInt(pixels[i * 4 + 3])) * (1.0 / 255.0);
    }

    if (width > 1) {
        row[0] = 2.0 * row[1] - row[2];
        row[width + 1] = 2.0 * row[width] - row[width - 1];
    } else {
        row[0] = row[1];
        row[2] = row[1];
    }
}
