//! Port of tiny-skia/src/shaders/radial_gradient.rs: radial and two-point
//! conical gradients.

const std = @import("std");
const Allocator = std.mem.Allocator;
const tsp = @import("../../path/root.zig");
const scalar = @import("../../path/scalar.zig");
const color = @import("../color.zig");
const pipeline = @import("../pipeline/root.zig");
const gradient_mod = @import("gradient.zig");
const root = @import("root.zig");

const ColorSpace = color.ColorSpace;
const Transform = tsp.Transform;
const Point = tsp.Point;
const Shader = root.Shader;
const SpreadMode = root.SpreadMode;
const GradientStop = gradient_mod.GradientStop;
const Gradient = gradient_mod.Gradient;
const Hook = gradient_mod.Hook;

const DEGENERATE_THRESHOLD = gradient_mod.DEGENERATE_THRESHOLD;

/// Data of a focal gradient, after mapping the focal point to (0, 0).
const FocalData = struct {
    r1: f32 = 0.0, // r1 after mapping focal point to (0, 0)
    focal_x: f32 = 0.0, // f
    is_swapped: bool = false,

    fn set(self: *FocalData, r0_in: f32, r1_in: f32, matrix: *Transform) bool {
        var r0 = r0_in;
        var r1 = r1_in;

        self.is_swapped = false;
        self.focal_x = r0 / (r0 - r1);

        if (gradient_mod.isNearlyZero(self.focal_x - 1.0)) {
            // swap r0, r1
            matrix.* = matrix.postTranslate(-1.0, 0.0).postScale(-1.0, 1.0);
            std.mem.swap(f32, &r0, &r1);
            self.focal_x = 0.0; // because r0 is now 0
            self.is_swapped = true;
        }

        // Map {focal point, (1, 0)} to {(0, 0), (1, 0)}
        const from = [2]Point{ .{ .x = self.focal_x, .y = 0.0 }, .{ .x = 1.0, .y = 0.0 } };
        const to = [2]Point{ .{ .x = 0.0, .y = 0.0 }, .{ .x = 1.0, .y = 0.0 } };

        const focal_matrix = tsPolyToPoly(from[0], from[1], to[0], to[1]) orelse return false;
        matrix.* = matrix.postConcat(focal_matrix);

        self.r1 = r1 / @abs(1.0 - self.focal_x); // focalMatrix has a scale of 1/(1-f).

        // The following transformations are just to accelerate the shader computation by saving
        // some arithmetic operations.
        if (self.isFocalOnCircle()) {
            matrix.* = matrix.postScale(0.5, 0.5);
        } else {
            matrix.* = matrix.postScale(
                self.r1 / (self.r1 * self.r1 - 1.0),
                1.0 / @sqrt(@abs(self.r1 * self.r1 - 1.0)),
            );
        }

        matrix.* = matrix.postScale(@abs(1.0 - self.focal_x), @abs(1.0 - self.focal_x)); // scale |1 - f|

        return true;
    }

    fn isFocalOnCircle(self: *const FocalData) bool {
        return gradient_mod.isNearlyZero(1.0 - self.r1);
    }

    fn isWellBehaved(self: *const FocalData) bool {
        return !self.isFocalOnCircle() and self.r1 > 1.0;
    }

    fn isNativelyFocal(self: *const FocalData) bool {
        return gradient_mod.isNearlyZero(self.focal_x);
    }
};

const GradientType = union(enum) {
    radial: struct {
        radius1: f32,
        radius2: f32,
    },
    strip: struct {
        scaled_r0: f32,
    },
    focal: FocalData,
};

/// A radial or two-point conical gradient shader.
pub const RadialGradient = struct {
    base: Gradient,
    gradient_type: GradientType,

    /// Returns `null` when the gradient cannot be drawn. Stops are copied into `arena`.
    pub fn init(
        arena: Allocator,
        start_point: Point,
        start_radius: f32,
        end_point: Point,
        end_radius: f32,
        stops: []const GradientStop,
        mode: SpreadMode,
        transform: Transform,
    ) Allocator.Error!?Shader {
        if (start_radius < 0.0 or end_radius < 0.0) {
            return null;
        }

        switch (stops.len) {
            0 => return null,
            1 => return .{ .solid_color = stops[0].color },
            else => {},
        }

        _ = transform.invert() orelse return null;

        const length = gradient_mod.pointLength(gradient_mod.pointSub(start_point, end_point));
        if (!std.math.isFinite(length)) {
            return null;
        }

        if (gradient_mod.isNearlyZeroWithin(length, DEGENERATE_THRESHOLD)) {
            if (gradient_mod.isNearlyEqualWithin(start_radius, end_radius, DEGENERATE_THRESHOLD)) {
                // Degenerate case, where the interpolation region area approaches zero. The proper
                // behavior depends on the tile mode, which is consistent with the default degenerate
                // gradient behavior, except when mode = clamp and the radii > 0.
                if (mode == .pad and end_radius > DEGENERATE_THRESHOLD) {
                    // The interpolation region becomes an infinitely thin ring at the radius, so the
                    // final gradient will be the first color repeated from p=0 to 1, and then a hard
                    // stop switching to the last color at p=1.
                    const start_color = stops[0].color;
                    const end_color = stops[stops.len - 1].color;

                    const new_stops = [3]GradientStop{
                        GradientStop.init(0.0, start_color),
                        GradientStop.init(1.0, start_color),
                        GradientStop.init(1.0, end_color),
                    };

                    // If the center positions are the same, then the gradient is the radial variant
                    // of a 2 pt conical gradient, an actual radial gradient (startRadius == 0), or
                    // it is fully degenerate (startRadius == endRadius).
                    // We can treat this gradient as a simple radial, which is faster. If we got
                    // here, we know that endRadius is not equal to 0, so this produces a meaningful
                    // gradient
                    return newRadialUnchecked(arena, start_point, end_radius, &new_stops, mode, transform);
                }

                // TODO: Consider making a degenerate gradient
                return null;
            }

            if (gradient_mod.isNearlyZeroWithin(start_radius, DEGENERATE_THRESHOLD)) {
                // If the center positions are the same, then the gradient
                // is the radial variant of a 2 pt conical gradient,
                // an actual radial gradient (startRadius == 0),
                // or it is fully degenerate (startRadius == endRadius).
                // We can treat this gradient as a simple radial, which is faster. If we got here,
                // we know that endRadius is not equal to 0, so this produces a meaningful gradient.
                return newRadialUnchecked(arena, start_point, end_radius, stops, mode, transform);
            }
        }

        return create(arena, start_point, start_radius, end_point, end_radius, stops, mode, transform);
    }

    pub fn isOpaque(self: *const RadialGradient) bool {
        return self.base.colors_are_opaque;
    }

    pub fn pushStages(self: *const RadialGradient, arena: Allocator, cs: ColorSpace, p: *pipeline.RasterPipelineBuilder) Allocator.Error!bool {
        const pp: [2]f32 = switch (self.gradient_type) {
            .radial => |r| if (r.radius1 == 0.0)
                .{ 1.0, 0.0 }
            else blk: {
                const d_radius = r.radius2 - r.radius1;
                // For concentric gradients: t = t * scale + bias
                const q0 = @max(r.radius1, r.radius2) / d_radius;
                const q1 = -r.radius1 / d_radius;
                break :blk .{ q0, q1 };
            },
            .strip => |s| .{ s.scaled_r0 * s.scaled_r0, 0.0 }, // p1 unused
            .focal => |fd| .{ 1.0 / fd.r1, fd.focal_x },
        };
        const p0 = pp[0];
        const p1 = pp[1];

        p.ctx.two_point_conical_gradient = .{
            .mask = @splat(0),
            .p0 = p0,
            .p1 = p1,
        };

        const hooks: StageHooks = .{ .gradient_type = self.gradient_type, .p0 = p0, .p1 = p1 };
        return self.base.pushStages(
            arena,
            p,
            cs,
            .{ .ctx = &hooks, .call = StageHooks.pre },
            .{ .ctx = &hooks, .call = StageHooks.post },
        );
    }
};

/// The stages that depend on the gradient type, pushed before and after the shared ones.
const StageHooks = struct {
    gradient_type: GradientType,
    p0: f32,
    p1: f32,

    fn pre(ctx: *const anyopaque, p: *pipeline.RasterPipelineBuilder) void {
        const self: *const StageHooks = @ptrCast(@alignCast(ctx));
        switch (self.gradient_type) {
            .radial => {
                p.push(.xy_to_radius);
                // Apply scale/bias to map t from [0, 1] based on r_max to proper t where
                // t=0 at r0 and t=1 at r1
                if (!(self.p0 == 1.0 and self.p1 == 0.0)) {
                    p.push(.apply_concentric_scale_bias);
                }
            },
            .strip => {
                p.push(.xy_to_2pt_conical_strip);
                p.push(.mask_2pt_conical_nan);
            },
            .focal => |fd| {
                if (fd.isFocalOnCircle()) {
                    p.push(.xy_to_2pt_conical_focal_on_circle);
                } else if (fd.isWellBehaved()) {
                    p.push(.xy_to_2pt_conical_well_behaved);
                } else if (fd.is_swapped or (1.0 - fd.focal_x) < 0.0) {
                    p.push(.xy_to_2pt_conical_smaller);
                } else {
                    p.push(.xy_to_2pt_conical_greater);
                }

                if (!fd.isWellBehaved()) {
                    p.push(.mask_2pt_conical_degenerates);
                }

                if ((1.0 - fd.focal_x) < 0.0) {
                    p.push(.negate_x);
                }

                if (!fd.isNativelyFocal()) {
                    p.push(.alter_2pt_conical_compensate_focal);
                }

                if (fd.is_swapped) {
                    p.push(.alter_2pt_conical_unswap);
                }
            },
        }
    }

    fn post(ctx: *const anyopaque, p: *pipeline.RasterPipelineBuilder) void {
        const self: *const StageHooks = @ptrCast(@alignCast(ctx));
        switch (self.gradient_type) {
            .strip => p.push(.apply_vector_mask),
            .focal => |fd| {
                if (!fd.isWellBehaved()) {
                    p.push(.apply_vector_mask);
                }
            },
            .radial => {},
        }
    }
};

fn newRadialUnchecked(
    arena: Allocator,
    center: Point,
    radius: f32,
    stops: []const GradientStop,
    mode: SpreadMode,
    transform: Transform,
) Allocator.Error!?Shader {
    const inv = 1.0 / radius;
    const points_to_unit = Transform.fromTranslate(-center.x, -center.y).postScale(inv, inv);

    return .{ .radial_gradient = .{
        .base = try Gradient.init(arena, stops, mode, transform, points_to_unit),
        .gradient_type = .{ .radial = .{
            .radius1 = 0.0,
            .radius2 = radius,
        } },
    } };
}

fn create(
    arena: Allocator,
    c0: Point,
    r0: f32,
    c1: Point,
    r1: f32,
    stops: []const GradientStop,
    mode: SpreadMode,
    transform: Transform,
) Allocator.Error!?Shader {
    var gradient_type: GradientType = undefined;
    var gradient_matrix: Transform = undefined;

    if (gradient_mod.isNearlyZero(gradient_mod.pointLength(gradient_mod.pointSub(c0, c1)))) {
        if (gradient_mod.isNearlyZero(@max(r0, r1)) or gradient_mod.isNearlyEqual(r0, r1)) {
            // Degenerate case; avoid dividing by zero. Should have been caught
            // by caller but just in case, recheck here.
            return null;
        }

        // Concentric case: we can pretend we're radial (with a tiny twist).
        const scale = 1.0 / @max(r0, r1);
        gradient_matrix = Transform.fromTranslate(-c1.x, -c1.y).postScale(scale, scale);
        gradient_type = .{ .radial = .{
            .radius1 = r0,
            .radius2 = r1,
        } };
    } else {
        gradient_matrix = mapToUnitX(c0, c1) orelse return null;

        const d_center = gradient_mod.pointLength(gradient_mod.pointSub(c0, c1));
        if (gradient_mod.isNearlyZero(r0 - r1)) {
            const scaled_r0 = r0 / d_center;
            gradient_type = .{ .strip = .{ .scaled_r0 = scaled_r0 } };
        } else {
            gradient_type = .{ .focal = .{} };
        }
    }

    switch (gradient_type) {
        .focal => |*focal_data| {
            const d_center = gradient_mod.pointLength(gradient_mod.pointSub(c0, c1));
            if (!focal_data.set(r0 / d_center, r1 / d_center, &gradient_matrix)) {
                return null;
            }
        },
        else => {},
    }

    return .{ .radial_gradient = .{
        .base = try Gradient.init(arena, stops, mode, transform, gradient_matrix),
        .gradient_type = gradient_type,
    } };
}

fn mapToUnitX(origin: Point, x_is_one: Point) ?Transform {
    return tsPolyToPoly(
        origin,
        x_is_one,
        .{ .x = 0.0, .y = 0.0 },
        .{ .x = 1.0, .y = 0.0 },
    );
}

fn tsPolyToPoly(src1: Point, src2: Point, dst1: Point, dst2: Point) ?Transform {
    const tmp = fromPoly2(src1, src2);
    const res = tmp.invert() orelse return null;
    const tmp2 = fromPoly2(dst1, dst2);
    return tmp2.preConcat(res);
}

fn fromPoly2(p0: Point, p1: Point) Transform {
    return Transform.fromRow(
        p1.y - p0.y,
        p0.x - p1.x,
        p1.x - p0.x,
        p1.y - p0.y,
        p0.x,
        p0.y,
    );
}

test "radial gradient with equal centres and radii is degenerate" {
    const stops = [_]GradientStop{
        GradientStop.init(0.0, color.Color.BLACK),
        GradientStop.init(1.0, color.Color.WHITE),
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const s = try RadialGradient.init(
        arena_state.allocator(),
        .{ .x = 5, .y = 5 },
        0.0,
        .{ .x = 5, .y = 5 },
        10.0,
        &stops,
        .pad,
        Transform.identity,
    );
    try std.testing.expect(s != null);
}
