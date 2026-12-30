//! A raster pipeline blitter. Port of tiny-skia/src/pipeline/blitter.rs.
//!
//! Builds the four pipelines a paint needs (anti-aliased spans, rects, masks)
//! and runs them for each blit call.

const std = @import("std");
const Allocator = std.mem.Allocator;

const log = std.log.scoped(.zvg);

const color = @import("../color.zig");
const Color = color.Color;
const PremultipliedColorU8 = color.PremultipliedColorU8;
const AlphaU8 = color.AlphaU8;
const ALPHA_U8_OPAQUE = color.ALPHA_U8_OPAQUE;
const ALPHA_U8_TRANSPARENT = color.ALPHA_U8_TRANSPARENT;
const BlendMode = @import("../blend_mode.zig").BlendMode;
const painter = @import("../painter.zig");
const Paint = painter.Paint;
const shaders = @import("../shaders/root.zig");
const Shader = shaders.Shader;
const pixmap_mod = @import("../pixmap.zig");
const PixmapRef = pixmap_mod.PixmapRef;
const SubPixmapMut = pixmap_mod.SubPixmapMut;
const mask_mod = @import("../mask.zig");
const SubMaskRef = mask_mod.SubMaskRef;
const geom = @import("../geom.zig");
const ScreenIntRect = geom.ScreenIntRect;
const alpha_runs = @import("../alpha_runs.zig");
const AlphaRun = alpha_runs.AlphaRun;
const blitter_mod = @import("../blitter.zig");
const Blitter = blitter_mod.Blitter;
const Mask = blitter_mod.Mask;

const root = @import("root.zig");
const RasterPipeline = root.RasterPipeline;
const RasterPipelineBuilder = root.RasterPipelineBuilder;
const AAMaskCtx = root.AAMaskCtx;
const MaskCtx = root.MaskCtx;
const Stage = root.Stage;

pub const RasterPipelineBlitter = struct {
    mask: ?SubMaskRef,
    pixmap_src: PixmapRef,
    pixmap: *SubPixmapMut,
    memset2d_color: ?PremultipliedColorU8,
    blit_anti_h_rp: RasterPipeline,
    blit_rect_rp: RasterPipeline,
    blit_mask_rp: RasterPipeline,
    is_mask: bool,

    /// Returns null when the paint draws nothing (or the mask does not match the pixmap).
    pub fn init(
        arena: Allocator,
        paint: *const Paint,
        mask: ?SubMaskRef,
        pixmap: *SubPixmapMut,
    ) Allocator.Error!?RasterPipelineBlitter {
        // Make sure that `mask` has the same size as `pixmap`.
        if (mask) |m| {
            if (m.size.width != pixmap.size.width or m.size.height != pixmap.size.height) {
                log.warn("Pixmap and Mask are expected to have the same size", .{});
                return null;
            }
        }

        // Fast-reject.
        // This is basically SkInterpretXfermode().
        switch (paint.blend_mode) {
            // `Destination` keep the pixmap unchanged. Nothing to do here.
            .destination => return null,
            .destination_in => if (paint.shader.isOpaque() and paint.isSolidColor()) return null,
            else => {},
        }

        // We can strength-reduce SourceOver into Source when opaque.
        var blend_mode = paint.blend_mode;
        if (paint.shader.isOpaque() and blend_mode == .source_over and mask == null) {
            blend_mode = .source;
        }

        // When we're drawing a constant color in Source mode, we can sometimes just memset.
        var memset2d_color: ?PremultipliedColorU8 = null;
        if (paint.isSolidColor() and blend_mode == .source and mask == null) {
            // Unlike Skia, our shader cannot be constant.
            // Therefore there is no need to run a raster pipeline to get shader's color.
            switch (paint.shader) {
                .solid_color => |c| memset2d_color = c.premultiply().toColorU8(),
                else => {},
            }
        }

        // Clear is just a transparent color memset.
        if (blend_mode == .clear and !paint.anti_alias and mask == null) {
            blend_mode = .source;
            memset2d_color = PremultipliedColorU8.TRANSPARENT;
        }

        const blit_anti_h_rp = blk: {
            var p = RasterPipelineBuilder.init();
            p.setForceHqPipeline(paint.force_hq_pipeline);
            if (!try paint.shader.pushStages(arena, paint.colorspace, &p)) return null;

            if (mask != null) {
                p.push(.mask_u8);
            }

            if (blend_mode.shouldPreScaleCoverage()) {
                p.push(.scale_1_float);
                p.push(.load_destination);
                if (paint.colorspace.expandDestStage()) |stage| {
                    p.push(stage);
                }
                if (blend_mode.toStage()) |blend_stage| {
                    p.push(blend_stage);
                }
            } else {
                p.push(.load_destination);
                if (paint.colorspace.expandDestStage()) |stage| {
                    p.push(stage);
                }
                if (blend_mode.toStage()) |blend_stage| {
                    p.push(blend_stage);
                }

                p.push(.lerp_1_float);
            }

            if (paint.colorspace.compressStage()) |stage| {
                p.push(stage);
            }
            p.push(.store);

            break :blk p.compile();
        };

        const blit_rect_rp = blk: {
            var p = RasterPipelineBuilder.init();
            p.setForceHqPipeline(paint.force_hq_pipeline);
            if (!try paint.shader.pushStages(arena, paint.colorspace, &p)) return null;

            if (mask != null) {
                p.push(.mask_u8);
            }

            if (blend_mode == .source_over and mask == null) {
                if (paint.colorspace.compressStage()) |stage| {
                    p.push(stage);
                }
                // TODO: ignore when dither_rate is non-zero
                p.push(.source_over_rgba);
            } else {
                if (blend_mode != .source) {
                    p.push(.load_destination);
                    if (blend_mode.toStage()) |blend_stage| {
                        if (paint.colorspace.expandDestStage()) |stage| {
                            p.push(stage);
                        }
                        p.push(blend_stage);
                    }
                }

                if (paint.colorspace.compressStage()) |stage| {
                    p.push(stage);
                }
                p.push(.store);
            }

            break :blk p.compile();
        };

        const blit_mask_rp = blk: {
            var p = RasterPipelineBuilder.init();
            p.setForceHqPipeline(paint.force_hq_pipeline);
            if (!try paint.shader.pushStages(arena, paint.colorspace, &p)) return null;

            if (mask != null) {
                p.push(.mask_u8);
            }

            if (blend_mode.shouldPreScaleCoverage()) {
                p.push(.scale_u8);
                p.push(.load_destination);
                if (paint.colorspace.expandDestStage()) |stage| {
                    p.push(stage);
                }
                if (blend_mode.toStage()) |blend_stage| {
                    p.push(blend_stage);
                }
            } else {
                p.push(.load_destination);
                if (paint.colorspace.expandDestStage()) |stage| {
                    p.push(stage);
                }
                if (blend_mode.toStage()) |blend_stage| {
                    p.push(blend_stage);
                }

                p.push(.lerp_u8);
            }

            if (paint.colorspace.compressStage()) |stage| {
                p.push(stage);
            }
            p.push(.store);

            break :blk p.compile();
        };

        const pixmap_src: PixmapRef = switch (paint.shader) {
            .pattern => |patt| patt.pixmap,
            // Just a dummy one.
            else => PixmapRef.fromBytes(&.{ 0, 0, 0, 0 }, 1, 1).?,
        };

        return .{
            .mask = mask,
            .pixmap_src = pixmap_src,
            .pixmap = pixmap,
            .memset2d_color = memset2d_color,
            .blit_anti_h_rp = blit_anti_h_rp,
            .blit_rect_rp = blit_rect_rp,
            .blit_mask_rp = blit_mask_rp,
            .is_mask = false,
        };
    }

    /// A blitter that writes coverage into an A8 mask pixmap.
    pub fn initMask(pixmap: *SubPixmapMut) ?RasterPipelineBlitter {
        const white = Color.WHITE;
        const c = white.premultiply();

        const memset2d_color = c.toColorU8();

        const blit_anti_h_rp = blk: {
            var p = RasterPipelineBuilder.init();
            p.pushUniformColor(c);
            p.push(.load_destination_u8);
            p.push(.lerp_1_float);
            p.push(.store_u8);
            break :blk p.compile();
        };

        const blit_rect_rp = blk: {
            var p = RasterPipelineBuilder.init();
            p.pushUniformColor(c);
            p.push(.store_u8);
            break :blk p.compile();
        };

        const blit_mask_rp = blk: {
            var p = RasterPipelineBuilder.init();
            p.pushUniformColor(c);
            p.push(.load_destination_u8);
            p.push(.lerp_u8);
            p.push(.store_u8);
            break :blk p.compile();
        };

        return .{
            .mask = null,
            .pixmap_src = PixmapRef.fromBytes(&.{ 0, 0, 0, 0 }, 1, 1).?,
            .pixmap = pixmap,
            .memset2d_color = memset2d_color,
            .blit_anti_h_rp = blit_anti_h_rp,
            .blit_rect_rp = blit_rect_rp,
            .blit_mask_rp = blit_mask_rp,
            .is_mask = true,
        };
    }

    fn maskCtx(self: *const RasterPipelineBlitter) MaskCtx {
        if (self.mask) |c| return c.maskCtx();
        return .{};
    }

    /// The `Blitter` interface. `ctx` points at a `RasterPipelineBlitter`.
    pub fn asBlitter(self: *RasterPipelineBlitter) Blitter {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable: Blitter.VTable = .{
        .blitH = adaptBlitH,
        .blitAntiH = adaptBlitAntiH,
        .blitV = adaptBlitV,
        .blitAntiH2 = adaptBlitAntiH2,
        .blitAntiV2 = adaptBlitAntiV2,
        .blitRect = adaptBlitRect,
        .blitMask = adaptBlitMask,
    };

    fn fromCtx(ctx: *anyopaque) *RasterPipelineBlitter {
        return @ptrCast(@alignCast(ctx));
    }

    fn adaptBlitH(ctx: *anyopaque, x: u32, y: u32, width: u32) void {
        fromCtx(ctx).blitH(x, y, width);
    }

    fn adaptBlitAntiH(ctx: *anyopaque, x: u32, y: u32, aa: []AlphaU8, runs: []AlphaRun) void {
        fromCtx(ctx).blitAntiH(x, y, aa, runs);
    }

    fn adaptBlitV(ctx: *anyopaque, x: u32, y: u32, height: u32, alpha: AlphaU8) void {
        fromCtx(ctx).blitV(x, y, height, alpha);
    }

    fn adaptBlitAntiH2(ctx: *anyopaque, x: u32, y: u32, alpha0: AlphaU8, alpha1: AlphaU8) void {
        fromCtx(ctx).blitAntiH2(x, y, alpha0, alpha1);
    }

    fn adaptBlitAntiV2(ctx: *anyopaque, x: u32, y: u32, alpha0: AlphaU8, alpha1: AlphaU8) void {
        fromCtx(ctx).blitAntiV2(x, y, alpha0, alpha1);
    }

    fn adaptBlitRect(ctx: *anyopaque, rect: *const ScreenIntRect) void {
        fromCtx(ctx).blitRect(rect.*);
    }

    fn adaptBlitMask(ctx: *anyopaque, mask: *const Mask, clip: *const ScreenIntRect) void {
        fromCtx(ctx).blitMask(mask, clip.*);
    }

    pub fn blitH(self: *RasterPipelineBlitter, x: u32, y: u32, width: u32) void {
        const r = ScreenIntRect.fromXywhSafe(x, y, width, 1);
        self.blitRect(r);
    }

    pub fn blitAntiH(self: *RasterPipelineBlitter, x_start: u32, y: u32, aa: []AlphaU8, runs: []AlphaRun) void {
        var x = x_start;
        const mask_ctx = self.maskCtx();

        var aa_offset: usize = 0;
        var run_offset: usize = 0;
        var run_opt = runs[0];
        while (run_opt) |run| {
            const width: u32 = run;

            switch (aa[aa_offset]) {
                ALPHA_U8_TRANSPARENT => {},
                ALPHA_U8_OPAQUE => {
                    self.blitH(x, y, width);
                },
                else => |alpha| {
                    self.blit_anti_h_rp.ctx.current_coverage = @as(f32, @floatFromInt(alpha)) * (@as(f32, 1.0) / @as(f32, 255.0));

                    const rect = ScreenIntRect.fromXywhSafe(x, y, width, 1);
                    self.blit_anti_h_rp.run(rect, .{}, mask_ctx, self.pixmap_src, self.pixmap);
                },
            }

            x += width;
            run_offset += run;
            aa_offset += run;
            run_opt = runs[run_offset];
        }
    }

    pub fn blitV(self: *RasterPipelineBlitter, x: u32, y: u32, height: u32, alpha: AlphaU8) void {
        const bounds = ScreenIntRect.fromXywhSafe(x, y, 1, height);

        const mask: Mask = .{
            .image = .{ alpha, alpha },
            .bounds = bounds,
            .row_bytes = 0, // so we reuse the 1 "row" for all of height
        };

        self.blitMask(&mask, bounds);
    }

    pub fn blitAntiH2(self: *RasterPipelineBlitter, x: u32, y: u32, alpha0: AlphaU8, alpha1: AlphaU8) void {
        const bounds = ScreenIntRect.fromXywh(x, y, 2, 1).?;

        const mask: Mask = .{
            .image = .{ alpha0, alpha1 },
            .bounds = bounds,
            .row_bytes = 2,
        };

        self.blitMask(&mask, bounds);
    }

    pub fn blitAntiV2(self: *RasterPipelineBlitter, x: u32, y: u32, alpha0: AlphaU8, alpha1: AlphaU8) void {
        const bounds = ScreenIntRect.fromXywh(x, y, 1, 2).?;

        const mask: Mask = .{
            .image = .{ alpha0, alpha1 },
            .bounds = bounds,
            .row_bytes = 1,
        };

        self.blitMask(&mask, bounds);
    }

    pub fn blitRect(self: *RasterPipelineBlitter, rect: ScreenIntRect) void {
        if (self.memset2d_color) |c| {
            if (self.is_mask) {
                var y: u32 = 0;
                while (y < rect.height) : (y += 1) {
                    const start = root.subOffset(self.pixmap, rect.x, rect.y + y);
                    const end = start + rect.width;
                    for (self.pixmap.data[start..end]) |*p| {
                        p.* = c.a;
                    }
                }
            } else {
                var y: u32 = 0;
                while (y < rect.height) : (y += 1) {
                    const start = root.subOffset(self.pixmap, rect.x, rect.y + y);
                    const end = start + rect.width;
                    for (self.pixmap.pixelsMut()[start..end]) |*p| {
                        p.* = c;
                    }
                }
            }

            return;
        }

        const mask_ctx = self.maskCtx();

        self.blit_rect_rp.run(rect, .{}, mask_ctx, self.pixmap_src, self.pixmap);
    }

    pub fn blitMask(self: *RasterPipelineBlitter, mask: *const Mask, clip: ScreenIntRect) void {
        const aa_mask_ctx: AAMaskCtx = .{
            .pixels = mask.image,
            .stride = mask.row_bytes,
            .shift = @as(usize, mask.bounds.x +% mask.bounds.y *% mask.row_bytes),
        };

        const mask_ctx = self.maskCtx();

        self.blit_mask_rp.run(clip, aa_mask_ctx, mask_ctx, self.pixmap_src, self.pixmap);
    }
};
