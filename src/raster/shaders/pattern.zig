//! Port of tiny-skia/src/shaders/pattern.rs: an image used as a paint.

const std = @import("std");
const log = std.log.scoped(.zvg);
const tsp = @import("../../path/root.zig");
const scalar = @import("../../path/scalar.zig");
const color = @import("../color.zig");
const blend_mode = @import("../blend_mode.zig");
const pipeline = @import("../pipeline/root.zig");
const pixmap_mod = @import("../pixmap.zig");
const root = @import("root.zig");

const ColorSpace = color.ColorSpace;
const BlendMode = blend_mode.BlendMode;
const Transform = tsp.Transform;
const PixmapRef = pixmap_mod.PixmapRef;
const SpreadMode = root.SpreadMode;
const Shader = root.Shader;

/// How an image is sampled.
pub const FilterQuality = enum {
    /// Nearest-neighbor. Low quality, but fastest.
    nearest,
    /// Bilinear.
    bilinear,
    /// Bicubic. High quality, but slow.
    bicubic,
};

/// Options for drawing a whole pixmap.
pub const PixmapPaint = struct {
    /// Pixmap opacity.
    ///
    /// Must be in 0..=1 range.
    ///
    /// Default: 1.0
    opacity: f32 = 1.0,

    /// Pixmap blending mode.
    ///
    /// Default: SourceOver
    blend_mode: BlendMode = .source_over,

    /// Pixmap sampling quality.
    ///
    /// Default: Nearest
    quality: FilterQuality = .nearest,

    pub const default: PixmapPaint = .{};
};

/// A pattern shader: a pixmap sampled through a transform.
pub const Pattern = struct {
    pixmap: PixmapRef,
    quality: FilterQuality,
    spread_mode: SpreadMode,
    opacity: f32,
    transform: Transform,

    /// `opacity` is clamped to 0..=1.
    pub fn init(
        pixmap: PixmapRef,
        spread_mode: SpreadMode,
        quality: FilterQuality,
        opacity: f32,
        transform: Transform,
    ) Shader {
        return .{ .pattern = .{
            .pixmap = pixmap,
            .spread_mode = spread_mode,
            .quality = quality,
            .opacity = scalar.normalizedClamped(opacity),
            .transform = transform,
        } };
    }

    pub fn pushStages(self: *const Pattern, cs: ColorSpace, p: *pipeline.RasterPipelineBuilder) bool {
        const ts = self.transform.invert() orelse {
            log.warn("failed to invert a pattern transform. Nothing will be rendered", .{});
            return false;
        };

        p.push(.seed_shader);
        p.pushTransform(ts);

        var quality = self.quality;
        if (ts.isIdentity() or ts.isTranslate()) {
            quality = .nearest;
        }

        if (quality == .bilinear) {
            if (ts.isTranslate()) {
                if (ts.tx == @trunc(ts.tx) and ts.ty == @trunc(ts.ty)) {
                    // When the matrix is just an integer translate, bilerp == nearest neighbor.
                    quality = .nearest;
                }
            }
        }

        const w: f32 = @floatFromInt(self.pixmap.size.width);
        const h: f32 = @floatFromInt(self.pixmap.size.height);

        // TODO: minimizing scale via mipmap
        switch (quality) {
            .nearest => {
                p.ctx.limit_x = .{
                    .scale = w,
                    .inv_scale = 1.0 / w,
                };
                p.ctx.limit_y = .{
                    .scale = h,
                    .inv_scale = 1.0 / h,
                };

                switch (self.spread_mode) {
                    .pad => {}, // The gather() stage will clamp for us.
                    .repeat => p.push(.repeat),
                    .reflect => p.push(.reflect),
                }

                p.push(.gather);
            },
            .bilinear => {
                p.ctx.sampler = .{
                    .spread_mode = self.spread_mode,
                    .inv_width = 1.0 / w,
                    .inv_height = 1.0 / h,
                };

                p.push(.bilinear);
            },
            .bicubic => {
                p.ctx.sampler = .{
                    .spread_mode = self.spread_mode,
                    .inv_width = 1.0 / w,
                    .inv_height = 1.0 / h,
                };

                p.push(.bicubic);

                // Bicubic filtering naturally produces out of range values on both sides of [0,1].
                p.push(.clamp_0);
                p.push(.clamp_a);
            },
        }

        // Unlike Skia, we do not support global opacity and only Pattern allows it.
        if (self.opacity != 1.0) {
            p.ctx.current_coverage = self.opacity;
            p.push(.scale_1_float);
        }

        if (cs.expandStage()) |stage| {
            // TODO: it would be better to gamma-expand prior to sampling, but
            // there isn't currently an intermediate pipeline stage for that.
            p.push(stage);
        }

        return true;
    }
};
