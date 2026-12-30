//! Port of filtra_core (lib.rs, rect.rs, color_space.rs, convolve_matrix.rs,
//! turbulence.rs, lighting.rs and blur.rs): the pixel-level types and the blur
//! decisions shared by the filter code. From `filtra-repo/filtra_core/src`.
//!
//! `Span` is a tuple struct in Rust (`Span(pub i64, pub i64)`); its two fields
//! are called `start` and `end` here.
const std = @import("std");
const Allocator = std.mem.Allocator;
const EdgeMode = @import("types.zig").EdgeMode;

/// A rectangle of whole pixels, from `(x0, y0)` inclusive to `(x1, y1)` exclusive.
pub const IntRect = struct {
    /// The left edge.
    x0: i32 = 0,
    /// The top edge.
    y0: i32 = 0,
    /// The right edge.
    x1: i32 = 0,
    /// The bottom edge.
    y1: i32 = 0,

    /// Creates a rectangle from its edges.
    pub fn init(x0: i32, y0: i32, x1: i32, y1: i32) IntRect {
        return .{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1 };
    }

    /// The width, or 0 if the rectangle is empty.
    pub fn width(self: IntRect) u32 {
        return @intCast(std.math.clamp(@as(i64, self.x1) - @as(i64, self.x0), 0, std.math.maxInt(u32)));
    }

    /// The height, or 0 if the rectangle is empty.
    pub fn height(self: IntRect) u32 {
        return @intCast(std.math.clamp(@as(i64, self.y1) - @as(i64, self.y0), 0, std.math.maxInt(u32)));
    }

    /// Whether the rectangle contains no pixels.
    pub fn isEmpty(self: IntRect) bool {
        return self.x0 >= self.x1 or self.y0 >= self.y1;
    }

    /// The pixels in both rectangles.
    pub fn intersect(self: IntRect, other: IntRect) IntRect {
        return .init(
            @max(self.x0, other.x0),
            @max(self.y0, other.y0),
            @min(self.x1, other.x1),
            @min(self.y1, other.y1),
        );
    }
};

/// The color space of an image.
pub const ColorSpace = enum {
    /// Gamma-encoded sRGB.
    srgb,
    /// Linear-light sRGB.
    linear_rgb,
};

/// A convolution with a matrix of weights (`feConvolveMatrix`).
pub const Convolution = struct {
    /// The number of columns and rows of `weights`.
    size: [2]u32,
    /// The weights in row-major order, each multiplying the pixel it covers.
    weights: []const f32,
    /// The column and row of the weight that covers the pixel being computed.
    target: [2]u32,
    /// The value added to alpha, and times alpha to each color.
    bias: f32,
    /// How the input is extended beyond the edges of the target.
    edge_mode: EdgeMode,
    /// Whether only the unpremultiplied colors are convolved, keeping alpha.
    preserve_alpha: bool,
};

/// Perlin turbulence (`feTurbulence`).
pub const Turbulence = struct {
    /// The base frequencies along the x- and y-axis, in cycles per pixel.
    base_frequency: [2]f32,
    /// The number of octaves.
    octaves: u32,
    /// The seed of the random numbers.
    seed: i64,
    /// The pixels the noise tiles, if it is stitched.
    stitch_tile: ?IntRect,
    /// Whether to sum the octaves (`fractalNoise`) instead of their absolute values.
    fractal_noise: bool,
    /// The position of the noise's origin in pixels.
    origin: [2]f32,
};

/// Lighting of the alpha of an image as a height map (`feDiffuseLighting`, `feSpecularLighting`).
pub const Lighting = struct {
    /// The reflection model.
    reflection: Reflection,
    /// The height of the surface where alpha is 1, in user units.
    surface_scale: f32,
    /// The light source in user space.
    light: Light,
    /// The color of the light in the color space of the result.
    color: [3]f32,
    /// The number of pixels per user unit along the x- and y-axis.
    scale: [2]f32,
    /// The position of the user-space origin in pixels.
    origin: [2]f32,
};

/// The reflection model of a lighting primitive.
pub const Reflection = union(enum) {
    /// The diffuse term of the Phong model, which is opaque.
    diffuse: struct {
        /// The diffuse constant `kd`.
        constant: f32,
    },
    /// The specular term of the Blinn-Phong model, whose alpha is its largest color.
    specular: struct {
        /// The specular constant `ks`.
        constant: f32,
        /// The specular exponent.
        exponent: f32,
    },
};

/// The light source of a lighting primitive, in user space.
pub const Light = union(enum) {
    /// An infinitely distant light.
    distant: struct {
        /// The unit vector pointing to the light.
        direction: [3]f32,
    },
    /// A positional light.
    point: struct {
        /// The position.
        position: [3]f32,
    },
    /// A positional light projecting a cone.
    spot: struct {
        /// The position.
        position: [3]f32,
        /// The unit vector the light points along, or zero if it points at itself.
        direction: [3]f32,
        /// The exponent controlling how focused the light is.
        exponent: f32,
        /// The cosine of the cone's half-angle, if the light has a cone.
        cone: ?f32,
    },
};

/// The decimation of Gaussian blurs.
pub const Blur = union(enum) {
    /// The input unchanged.
    unchanged,
    /// A transparent result.
    transparent,
    /// The input decimated.
    decimated: struct {
        /// The passes in execution order.
        passes: []const Pass,
        /// The weights of the Gaussian along x and y from the centre outwards, in units of 2^-15.
        weights: [2][]const u16,
    },

    /// The blur of `source` into `target` with the standard deviations `std_dev` in pixels.
    pub fn init(arena: Allocator, std_dev: [2]f32, source: IntRect, target: IntRect) Allocator.Error!Blur {
        const axes: [2]Axis = .{ try .init(arena, std_dev[0]), try .init(arena, std_dev[1]) };

        if (axes[0].weights.len == 0 and axes[1].weights.len == 0) return .unchanged;

        // The blur is decimated: each axis is halved with [1, 3, 3, 1] / 8 until a variance of at
        // most 4 is left, that rest is a small Gaussian on the coarsest image, and the image is
        // then doubled back with [1, 3] / 4 interpolation. Halving and doubling each add a
        // variance of 0.75 in the finer grid, and a variance in the coarser grid is four times as
        // large in the finer one, so the passes add up to the requested variance. Each level has
        // half the pixels of the one before along every halved axis, which keeps the work per
        // pixel constant for any blur.
        const levels = @max(axes[0].halvings, axes[1].halvings);
        const source_spans = spans(source);
        const target_spans = spans(target);
        const layout: [2]Layout = .{
            try .init(arena, &axes[0], levels, source_spans[0], target_spans[0]),
            try .init(arena, &axes[1], levels, source_spans[1], target_spans[1]),
        };

        if (layout[0].up[0].isEmpty() or layout[1].up[0].isEmpty()) return .transparent;

        const passes = try arena.alloc(Pass, 2 * levels + 1);
        for (0..levels) |level| {
            passes[level] = .{
                .ops = resampling(&axes, level, .halve),
                .spans = .{ layout[0].down[level + 1], layout[1].down[level + 1] },
            };
        }
        passes[levels] = .{
            .ops = .{ gauss(&axes[0]), gauss(&axes[1]) },
            .spans = .{ layout[0].up[levels], layout[1].up[levels] },
        };
        for (0..levels) |i| {
            const level = levels - 1 - i;
            passes[levels + 1 + i] = .{
                .ops = resampling(&axes, level, .double),
                .spans = .{ layout[0].up[level], layout[1].up[level] },
            };
        }

        return .{ .decimated = .{
            .passes = passes,
            .weights = .{ axes[0].weights, axes[1].weights },
        } };
    }
};

fn resampling(axes: *const [2]Axis, level: usize, op: Op) [2]Op {
    var ops: [2]Op = undefined;
    for (0..2) |a| ops[a] = if (level < axes[a].halvings) op else .copy;
    return ops;
}

fn gauss(axis: *const Axis) Op {
    return if (axis.weights.len == 0) .copy else .gauss;
}

/// One pass of a blur.
pub const Pass = struct {
    /// The operations along x and y.
    ops: [2]Op,
    /// The pixels the pass computes along x and y.
    spans: [2]Span,
};

/// The operation of a pass along one axis.
pub const Op = enum {
    /// The pixels unchanged.
    copy,
    /// [1, 3, 3, 1] / 8 to every other pixel.
    halve,
    /// [1, 3] / 4 and [3, 1] / 4 between the pixels.
    double,
    /// The Gaussian with the weights of the axis.
    gauss,
};

/// Columns or rows from `start` inclusive to `end` exclusive.
pub const Span = struct {
    start: i64,
    end: i64,

    /// The span without pixels.
    pub const empty: Span = .{ .start = 0, .end = 0 };

    /// The span from `start` to `end`.
    pub fn init(start: i64, end: i64) Span {
        return if (start < end) .{ .start = start, .end = end } else empty;
    }

    /// The number of pixels.
    pub fn len(self: Span) usize {
        // Wraps like Rust's `as usize` for an inverted span.
        const diff: i64 = self.end -% self.start;
        return @intCast(@as(u64, @bitCast(diff)));
    }

    /// Whether the span has no pixels.
    pub fn isEmpty(self: Span) bool {
        return self.start >= self.end;
    }

    /// Whether the span contains pixel `i`.
    pub fn contains(self: Span, i: i64) bool {
        return i >= self.start and i < self.end;
    }

    /// The pixels in both spans.
    pub fn intersect(self: Span, other: Span) Span {
        return .init(@max(self.start, other.start), @min(self.end, other.end));
    }

    /// The span extended by `by` pixels on both sides.
    pub fn grow(self: Span, by: i64) Span {
        if (self.isEmpty()) return empty;
        return .init(self.start - by, self.end + by);
    }

    /// The pixels that halving this span makes non-zero.
    pub fn halved(self: Span) Span {
        if (self.isEmpty()) return empty;
        return .init(@divFloor(self.start - 1, 2), @divFloor(self.end, 2) + 1);
    }

    /// The pixels that doubling this span makes non-zero, and that halving reads for it.
    pub fn doubled(self: Span) Span {
        if (self.isEmpty()) return empty;
        return .init(2 * self.start - 1, 2 * self.end + 1);
    }

    /// The coarser pixels that doubling into this span reads.
    pub fn doublingReads(self: Span) Span {
        if (self.isEmpty()) return empty;
        return .init(@divFloor(self.start, 2) - 1, @divFloor(self.end - 1, 2) + 2);
    }
};

/// The columns and rows of `rect`.
pub fn spans(rect: IntRect) [2]Span {
    return .{ .init(rect.x0, rect.x1), .init(rect.y0, rect.y1) };
}

const Axis = struct {
    halvings: usize,
    /// The weight of the centre followed by those of the distances 1, 2, …, summing to 2^15 over
    /// both sides; empty for an axis that isn't blurred.
    weights: []const u16,

    fn init(arena: Allocator, std_dev: f32) Allocator.Error!Axis {
        if (std.math.isNan(std_dev) or std_dev <= 0.0) return .{ .halvings = 0, .weights = &.{} };

        const clamped: f64 = @min(std_dev, max_std_dev);
        var variance = clamped * clamped;
        var halvings: usize = 0;

        while (variance > 4.0) {
            variance = (variance - 1.5) / 4.0;
            halvings += 1;
        }

        const radius: usize = std.math.lossyCast(usize, @ceil(3.0 * @sqrt(variance)));
        const exact = try arena.alloc(f64, radius + 1);
        for (exact, 0..) |*w, i| {
            const sq: f64 = @floatFromInt(i * i);
            w.* = @exp(-sq / (2.0 * variance));
        }
        var rest: f64 = 0.0;
        for (exact[1..]) |w| rest += w;
        const total = exact[0] + 2.0 * rest;

        const weights = try arena.alloc(u16, radius + 1);
        for (exact, weights) |w, *out| {
            out.* = std.math.lossyCast(u16, @round(w / total * 32768.0));
        }
        var sum: u32 = weights[0];
        for (weights[1..]) |w| sum += 2 * @as(u32, w);
        // The rounding error goes to the centre. A lone centre weight of 2^15 doesn't fit the
        // 15-bit range, and 2^15 - 1 leaves every 8-bit value unchanged.
        const adjusted = (@as(u32, weights[0]) +% 32768) -% sum;
        weights[0] = @intCast(@min(adjusted, 32767));

        return .{ .halvings = halvings, .weights = weights };
    }
};

/// The pixels each pass computes along one axis.
const Layout = struct {
    /// The halved levels, indexed by level from 1.
    down: []Span,
    /// The Gaussian on the coarsest level and the levels doubled from it, indexed by level.
    up: []Span,

    fn init(arena: Allocator, axis: *const Axis, levels: usize, source: Span, target: Span) Allocator.Error!Layout {
        const data = try arena.alloc(Span, levels + 1);
        const needed = try arena.alloc(Span, levels + 1);
        data[0] = source;
        needed[0] = target;

        for (0..levels) |level| {
            data[level + 1] = resampled(axis, level, data[level], Span.halved);
            needed[level + 1] = resampled(axis, level, needed[level], Span.doublingReads);
        }

        const radius: i64 = @intCast(axis.weights.len -| 1);
        const gauss_span = needed[levels].intersect(data[levels].grow(radius));
        const down = try arena.alloc(Span, levels + 1);
        @memset(down, Span.empty);

        if (levels > 0) {
            down[levels] = gauss_span.grow(radius).intersect(data[levels]);
        }

        var level: usize = levels;
        while (level > 1) {
            level -= 1;
            const read = resampled(axis, level, down[level + 1], Span.doubled);
            down[level] = read.intersect(data[level]);
        }

        const up = try arena.alloc(Span, levels + 1);
        @memset(up, gauss_span);

        level = levels;
        while (level > 0) {
            level -= 1;
            const spread = resampled(axis, level, up[level + 1], Span.doubled);
            up[level] = needed[level].intersect(spread);
        }

        return .{ .down = down, .up = up };
    }
};

fn resampled(axis: *const Axis, level: usize, span: Span, comptime resample: fn (Span) Span) Span {
    return if (level < axis.halvings) resample(span) else span;
}

/// Beyond this, a blur spreads any image too thin to leave a visible pixel.
const max_std_dev: f32 = 1e11;

test "a zero deviation leaves the blur unchanged" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const rect: IntRect = .init(0, 0, 10, 10);
    const blur = try Blur.init(arena.allocator(), .{ 0, 0 }, rect, rect);
    try std.testing.expect(blur == .unchanged);
}

test "Span arithmetic follows the Rust helpers" {
    try std.testing.expectEqual(Span.empty, Span.init(3, 3));
    try std.testing.expectEqual(Span{ .start = -1, .end = 3 }, Span.init(0, 2).grow(1));
    try std.testing.expectEqual(Span{ .start = -1, .end = 2 }, Span.init(0, 3).halved());
    try std.testing.expectEqual(Span{ .start = -1, .end = 3 }, Span.init(0, 2).doubled().intersect(Span.init(-5, 3)));
}
