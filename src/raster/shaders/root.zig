//! Port of tiny-skia/src/shaders/mod.rs: the `Shader` union and the spread modes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.zvg);
const tsp = @import("../../path/root.zig");
const scalar = @import("../../path/scalar.zig");
const color = @import("../color.zig");
const pipeline = @import("../pipeline/root.zig");
const gradient_mod = @import("gradient.zig");
const linear_mod = @import("linear_gradient.zig");
const radial_mod = @import("radial_gradient.zig");
const sweep_mod = @import("sweep_gradient.zig");
const pattern_mod = @import("pattern.zig");

pub const GradientStop = gradient_mod.GradientStop;
pub const LinearGradient = linear_mod.LinearGradient;
pub const RadialGradient = radial_mod.RadialGradient;
pub const SweepGradient = sweep_mod.SweepGradient;
pub const FilterQuality = pattern_mod.FilterQuality;
pub const Pattern = pattern_mod.Pattern;
pub const PixmapPaint = pattern_mod.PixmapPaint;

const Color = color.Color;
const ColorSpace = color.ColorSpace;
const Transform = tsp.Transform;

/// How a gradient or pattern continues outside 0..=1.
pub const SpreadMode = enum {
    pad,
    reflect,
    repeat,

    /// `Pad` is the default.
    pub const default: SpreadMode = .pad;
};

/// The source of colour for a paint.
pub const Shader = union(enum) {
    solid_color: Color,
    linear_gradient: LinearGradient,
    radial_gradient: RadialGradient,
    sweep_gradient: SweepGradient,
    pattern: Pattern,

    pub fn isOpaque(self: *const Shader) bool {
        return switch (self.*) {
            .solid_color => |c| c.isOpaque(),
            .linear_gradient => |g| g.isOpaque(),
            // A radial gradient may have points that are "undefined" so we just assume that it is
            // not opaque.
            .radial_gradient => false,
            .sweep_gradient => |g| g.isOpaque(),
            .pattern => false,
        };
    }

    // Unlike Skia, we do not have is_constant, because we don't have Color shaders.
    /// Pushes the stages that compute the colour. Returns `false` when nothing
    /// can be rendered. Gradients may need memory for their tables: it comes from `arena`.
    pub fn pushStages(self: *const Shader, arena: Allocator, cs: ColorSpace, p: *pipeline.RasterPipelineBuilder) Allocator.Error!bool {
        return switch (self.*) {
            .solid_color => |c| blk: {
                const pc = cs.expandColor(c).premultiply();
                p.pushUniformColor(pc);
                break :blk true;
            },
            .linear_gradient => |*g| try g.pushStages(arena, cs, p),
            .radial_gradient => |*g| try g.pushStages(arena, cs, p),
            .sweep_gradient => |*g| try g.pushStages(arena, cs, p),
            .pattern => |*patt| patt.pushStages(cs, p),
        };
    }

    pub fn transform(self: *Shader, ts: Transform) void {
        switch (self.*) {
            .solid_color => {},
            .linear_gradient => |*g| {
                g.base.transform = g.base.transform.postConcat(ts);
            },
            .radial_gradient => |*g| {
                g.base.transform = g.base.transform.postConcat(ts);
            },
            .sweep_gradient => |*g| {
                g.base.transform = g.base.transform.postConcat(ts);
            },
            .pattern => |*p| {
                p.transform = p.transform.postConcat(ts);
            },
        }
    }

    pub fn applyOpacity(self: *Shader, opacity: f32) void {
        switch (self.*) {
            .solid_color => |*c| {
                c.applyOpacity(opacity);
            },
            .linear_gradient => |*g| {
                g.base.applyOpacity(opacity);
            },
            .radial_gradient => |*g| {
                g.base.applyOpacity(opacity);
            },
            .sweep_gradient => |*g| {
                g.base.applyOpacity(opacity);
            },
            .pattern => |*p| {
                // The product of two values in 0..=1 stays in 0..=1.
                p.opacity = scalar.normalized(p.opacity * color.bound(opacity, 0.0, 1.0)).?;
            },
        }
    }
};

test "shader solid colour is opaque" {
    const s: Shader = .{ .solid_color = Color.BLACK };
    try std.testing.expect(s.isOpaque());
}
