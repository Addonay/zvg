//! Port of tiny-skia/src/shaders/linear_gradient.rs.

const std = @import("std");
const Allocator = std.mem.Allocator;
const tsp = @import("../../path/root.zig");
const color = @import("../color.zig");
const pipeline = @import("../pipeline/root.zig");
const gradient_mod = @import("gradient.zig");
const root = @import("root.zig");

const Color = color.Color;
const ColorSpace = color.ColorSpace;
const Transform = tsp.Transform;
const Point = tsp.Point;
const Shader = root.Shader;
const SpreadMode = root.SpreadMode;
const GradientStop = gradient_mod.GradientStop;
const Gradient = gradient_mod.Gradient;

/// A linear gradient shader.
pub const LinearGradient = struct {
    base: Gradient,

    /// Returns `null` when the gradient cannot be drawn. Stops are copied into `arena`.
    pub fn init(
        arena: Allocator,
        start: Point,
        end: Point,
        stops: []const GradientStop,
        mode: SpreadMode,
        transform: Transform,
    ) Allocator.Error!?Shader {
        if (stops.len == 0) {
            return null;
        }

        if (stops.len == 1) {
            return .{ .solid_color = stops[0].color };
        }

        const length = gradient_mod.pointLength(gradient_mod.pointSub(end, start));
        if (!std.math.isFinite(length)) {
            return null;
        }

        if (gradient_mod.isNearlyZeroWithin(length, gradient_mod.DEGENERATE_THRESHOLD)) {
            // Degenerate gradient, the only tricky complication is when in clamp mode,
            // the limit of the gradient approaches two half planes of solid color
            // (first and last). However, they are divided by the line perpendicular
            // to the start and end point, which becomes undefined once start and end
            // are exactly the same, so just use the end color for a stable solution.
            // Except for special circumstances of clamped gradients,
            // every gradient shape (when degenerate) can be mapped to the same fallbacks.
            // The specific shape factories must account for special clamped conditions separately,
            // this will always return the last color for clamped gradients.
            switch (mode) {
                .pad => {
                    // Depending on how the gradient shape degenerates,
                    // there may be a more specialized fallback representation
                    // for the factories to use, but this is a reasonable default.
                    return .{ .solid_color = stops[stops.len - 1].color };
                },
                .reflect, .repeat => {
                    // repeat and mirror are treated the same: the border colors are never visible,
                    // but approximate the final color as infinite repetitions of the colors, so
                    // it can be represented as the average color of the gradient.
                    return .{ .solid_color = averageGradientColor(stops) };
                },
            }
        }

        _ = transform.invert() orelse return null;
        const unit_ts = pointsToUnitTs(start, end) orelse return null;

        return .{ .linear_gradient = .{
            .base = try Gradient.init(arena, stops, mode, transform, unit_ts),
        } };
    }

    pub fn isOpaque(self: *const LinearGradient) bool {
        return self.base.colors_are_opaque;
    }

    pub fn pushStages(self: *const LinearGradient, arena: Allocator, cs: ColorSpace, p: *pipeline.RasterPipelineBuilder) Allocator.Error!bool {
        return self.base.pushStages(arena, p, cs, gradient_mod.no_hook, gradient_mod.no_hook);
    }
};

fn pointsToUnitTs(start: Point, end: Point) ?Transform {
    var vec = gradient_mod.pointSub(end, start);
    const mag = gradient_mod.pointLength(vec);
    const inv: f32 = if (mag != 0.0) 1.0 / mag else 0.0;
    // Point::scale
    vec.x *= inv;
    vec.y *= inv;

    var ts = tsFromSinCosAt(-vec.y, vec.x, start.x, start.y);
    ts = ts.postTranslate(-start.x, -start.y);
    ts = ts.postScale(inv, inv);
    return ts;
}

fn averageGradientColor(points: []const GradientStop) Color {
    const V4 = @Vector(4, f32);

    // The gradient is a piecewise linear interpolation between colors. For a given interval,
    // the integral between the two endpoints is 0.5 * (ci + cj) * (pj - pi), which provides that
    // intervals average color. The overall average color is thus the sum of each piece. The thing
    // to keep in mind is that the provided gradient definition may implicitly use p=0 and p=1.
    var blend: V4 = @splat(0.0);

    // Bake 1/(colorCount - 1) uniform stop difference into this scale factor
    const w_scale: V4 = @splat(0.5);

    for (0..points.len - 1) |i| {
        // Calculate the average color for the interval between pos(i) and pos(i+1)
        const c0 = loadColor(points[i].color);
        const c1 = loadColor(points[i + 1].color);

        // when pos == null, there are colorCount uniformly distributed stops, going from 0 to 1,
        // so pos[i + 1] - pos[i] = 1/(colorCount-1)
        const w = points[i + 1].position - points[i].position;

        blend += w_scale * @as(V4, @splat(w)) * (c1 + c0);
    }

    // Now account for any implicit intervals at the start or end of the stop definitions
    if (points[0].position > 0.0) {
        // The first color is fixed between p = 0 to pos[0], so 0.5 * (ci + cj) * (pj - pi)
        // becomes 0.5 * (c + c) * (pj - 0) = c * pj
        const c = loadColor(points[0].color);
        blend += @as(V4, @splat(points[0].position)) * c;
    }

    const last_idx = points.len - 1;
    if (points[last_idx].position < 1.0) {
        // The last color is fixed between pos[n-1] to p = 1, so 0.5 * (ci + cj) * (pj - pi)
        // becomes 0.5 * (c + c) * (1 - pi) = c * (1 - pi)
        const c = loadColor(points[last_idx].color);
        blend += (@as(V4, @splat(1.0)) - @as(V4, @splat(points[last_idx].position))) * c;
    }

    return Color.fromRgba(blend[0], blend[1], blend[2], blend[3]).?;
}

fn loadColor(c: Color) @Vector(4, f32) {
    return .{ c.r, c.g, c.b, c.a };
}

fn tsFromSinCosAt(sin: f32, cos: f32, px: f32, py: f32) Transform {
    const cos_inv = 1.0 - cos;
    return Transform.fromRow(
        cos,
        sin,
        -sin,
        cos,
        sdot(sin, py, cos_inv, px),
        sdot(-sin, px, cos_inv, py),
    );
}

fn sdot(a: f32, b: f32, c: f32, d: f32) f32 {
    return a * b + c * d;
}

test "linear gradient with one stop is solid" {
    const stops = [_]GradientStop{GradientStop.init(0.5, Color.WHITE)};
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const s = (try LinearGradient.init(arena_state.allocator(), .{ .x = 0, .y = 0 }, .{ .x = 10, .y = 0 }, &stops, .pad, Transform.identity)).?;
    try std.testing.expect(std.meta.activeTag(s) == .solid_color);
}
