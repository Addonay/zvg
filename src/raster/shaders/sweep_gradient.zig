//! Port of tiny-skia/src/shaders/sweep_gradient.rs: an angular gradient.

const std = @import("std");
const Allocator = std.mem.Allocator;
const tsp = @import("../../path/root.zig");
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

/// A sweep (angular) gradient shader.
pub const SweepGradient = struct {
    base: Gradient,
    t0: f32,
    t1: f32,

    /// Returns `null` when the gradient cannot be drawn. Stops are copied into `arena`.
    pub fn init(
        arena: Allocator,
        center: Point,
        start_angle: f32,
        end_angle: f32,
        stops: []const GradientStop,
        mode_in: SpreadMode,
        transform: Transform,
    ) Allocator.Error!?Shader {
        var mode = mode_in;

        if (!std.math.isFinite(start_angle) or !std.math.isFinite(end_angle) or start_angle > end_angle) {
            return null;
        }

        switch (stops.len) {
            0 => return null,
            1 => return .{ .solid_color = stops[0].color },
            else => {},
        }

        _ = transform.invert() orelse return null;

        if (gradient_mod.isNearlyEqualWithin(start_angle, end_angle, gradient_mod.DEGENERATE_THRESHOLD)) {
            if (mode == .pad and end_angle > gradient_mod.DEGENERATE_THRESHOLD) {
                // In this case, the first color is repeated from 0 to the angle, then a hardstop
                // switches to the last color (all other colors are compressed to the infinitely
                // thin interpolation region).
                const front_color = stops[0].color;
                const back_color = stops[stops.len - 1].color;

                const new_stops = [3]GradientStop{
                    GradientStop.init(0.0, front_color),
                    GradientStop.init(1.0, front_color),
                    GradientStop.init(1.0, back_color),
                };

                return init(arena, center, 0.0, end_angle, &new_stops, mode, transform);
            }

            // TODO: Consider making a degenerate fallback shader similar to Skia. Tiny Skia
            // currently opts to return `None` in some places.
            return null;
        }

        if (start_angle <= 0.0 and end_angle >= 360.0) {
            mode = .pad;
        }

        const t0 = start_angle / 360.0;
        const t1 = end_angle / 360.0;

        return .{ .sweep_gradient = .{
            .base = try Gradient.init(
                arena,
                stops,
                mode,
                transform,
                Transform.fromTranslate(-center.x, -center.y),
            ),
            .t0 = t0,
            .t1 = t1,
        } };
    }

    pub fn isOpaque(self: *const SweepGradient) bool {
        return self.base.colors_are_opaque;
    }

    pub fn pushStages(self: *const SweepGradient, arena: Allocator, cs: ColorSpace, p: *pipeline.RasterPipelineBuilder) Allocator.Error!bool {
        const scale = 1.0 / (self.t1 - self.t0);
        const bias = -scale * self.t0;

        p.ctx.two_point_conical_gradient.p0 = scale;
        p.ctx.two_point_conical_gradient.p1 = bias;

        const hooks: PreHook = .{ .scale = scale, .bias = bias };
        return self.base.pushStages(
            arena,
            p,
            cs,
            .{ .ctx = &hooks, .call = PreHook.pre },
            gradient_mod.no_hook,
        );
    }
};

/// The stage that maps the angle to t, pushed before the shared stages.
const PreHook = struct {
    scale: f32,
    bias: f32,

    fn pre(ctx: *const anyopaque, p: *pipeline.RasterPipelineBuilder) void {
        const self: *const PreHook = @ptrCast(@alignCast(ctx));
        p.push(.xy_to_unit_angle);
        if (self.scale != 1.0 and self.bias != 0.0) {
            p.push(.apply_concentric_scale_bias);
        }
    }
};
