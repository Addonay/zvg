//! Port of tiny-skia/src/painter.rs: `Paint`, `FillRule`, and the fill, stroke
//! and draw operations on `Pixmap` and `PixmapMut`. Large canvases are drawn in
//! tiles (`DrawTiler`), because the rasterizer uses 16.16 fixed point.
//!
//! Operations that need temporary memory take `gpa` first, and use an arena
//! over it that is freed before they return.

const std = @import("std");
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.zvg);
const tsp = @import("../path/root.zig");
const color = @import("color.zig");
const geom = @import("geom.zig");
const blend_mode = @import("blend_mode.zig");
const pipeline = @import("pipeline/root.zig");
const pixmap_mod = @import("pixmap.zig");
const mask_mod = @import("mask.zig");
const scan = @import("scan/root.zig");
const shaders = @import("shaders/root.zig");
const pattern_mod = @import("shaders/pattern.zig");

const Color = color.Color;
const ColorSpace = color.ColorSpace;
const BlendMode = blend_mode.BlendMode;
const Transform = tsp.Transform;
const Point = tsp.Point;
const Rect = tsp.Rect;
const IntRect = tsp.IntRect;
const Path = tsp.Path;
const Stroke = tsp.Stroke;
const ScreenIntRect = geom.ScreenIntRect;
const Pixmap = pixmap_mod.Pixmap;
const PixmapRef = pixmap_mod.PixmapRef;
const PixmapMut = pixmap_mod.PixmapMut;
const SubPixmapMut = pixmap_mod.SubPixmapMut;
const Mask = mask_mod.Mask;
const SubMaskRef = mask_mod.SubMaskRef;
const Shader = shaders.Shader;
const PixmapPaint = pattern_mod.PixmapPaint;

/// Fill rule used by the path operations.
pub const FillRule = enum {
    winding,
    even_odd,

    /// Winding is the default.
    pub const default: FillRule = .winding;
};

/// Controls how a shape is painted.
pub const Paint = struct {
    /// The source of the colour: a solid colour, a gradient or a pattern.
    shader: Shader = .{ .solid_color = Color.BLACK },
    blend_mode: BlendMode = .source_over,
    anti_alias: bool = true,
    colorspace: ColorSpace = .linear,
    force_hq_pipeline: bool = false,

    /// Black, source-over, anti-aliased.
    pub const default: Paint = .{};

    pub fn setColor(self: *Paint, c: Color) void {
        self.shader = .{ .solid_color = c };
    }

    pub fn setColorRgba8(self: *Paint, r: u8, g: u8, b: u8, a: u8) void {
        self.setColor(Color.fromRgba8(r, g, b, a));
    }

    pub fn isSolidColor(self: *const Paint) bool {
        return std.meta.activeTag(self.shader) == .solid_color;
    }
};

/// The scalar `SCALAR_NEARLY_ZERO` test of tiny-skia-path.
pub fn isNearlyZero(v: f32) bool {
    const nearly_zero: f32 = 1.0 / @as(f32, 4096.0);
    return @abs(v) <= nearly_zero;
}

fn fastLen(p: Point) f32 {
    var x = @abs(p.x);
    var y = @abs(p.y);
    if (x < y) {
        std.mem.swap(f32, &x, &y);
    }
    return x + y * 0.5;
}

/// Returns the coverage a hairline needs to fake a thin stroke, or `null`
/// when the stroke is too thick to be a hairline.
fn treatAsHairline(paint: *const Paint, stroke: *const Stroke, ts_in: Transform) ?f32 {
    std.debug.assert(stroke.width >= 0.0);
    if (stroke.width == 0.0) {
        return 1.0;
    }
    if (!paint.anti_alias) {
        return null;
    }
    var ts = ts_in;
    // We don't care about translate.
    ts.tx = 0.0;
    ts.ty = 0.0;
    // We need to try to fake a thick-stroke with a modulated hairline.
    var points = [_]Point{
        .{ .x = stroke.width, .y = 0.0 },
        .{ .x = 0.0, .y = stroke.width },
    };
    ts.mapPoints(&points);
    const len0 = fastLen(points[0]);
    const len1 = fastLen(points[1]);
    if (len0 <= 1.0 and len1 <= 1.0) {
        return (len0 + len1) * 0.5;
    }
    return null;
}

/// Returns `true` when the path coordinates are too big for the fixed point maths.
pub fn isTooBigForMath(path: *const Path) bool {
    // This value is just a guess. smaller is safer, but we don't want to reject largish paths
    // that we don't have to.
    const scale_down_to_allow_for_small_multiplies: f32 = 0.25;
    const max: f32 = std.math.floatMax(f32) * scale_down_to_allow_for_small_multiplies;

    const b = path.bounds;
    // use ! expression so we return true if bounds contains NaN
    return !(b.left >= -max and b.top >= -max and b.right <= max and b.bottom <= max);
}

/// Splits a canvas that is too big for the rasterizer into tiles of
/// `MAX_DIMENSIONS` pixels.
pub const DrawTiler = struct {
    image_width: u32,
    image_height: u32,
    x_offset: u32,
    y_offset: u32,
    finished: bool,

    // 8K is 1 too big, since 8K << supersample == 32768 which is too big for Fixed.
    pub const MAX_DIMENSIONS: u32 = 8192 - 1;

    fn required(image_width: u32, image_height: u32) bool {
        return image_width > MAX_DIMENSIONS or image_height > MAX_DIMENSIONS;
    }

    /// Returns a tiler, or `null` when the canvas fits in one tile.
    pub fn init(image_width: u32, image_height: u32) ?DrawTiler {
        if (required(image_width, image_height)) {
            return .{
                .image_width = image_width,
                .image_height = image_height,
                .x_offset = 0,
                .y_offset = 0,
                .finished = false,
            };
        } else {
            return null;
        }
    }

    pub fn next(self: *DrawTiler) ?ScreenIntRect {
        if (self.finished) {
            return null;
        }

        // TODO: iterate only over tiles that actually affected by the shape
        if (self.x_offset < self.image_width and self.y_offset < self.image_height) {
            const h = if (self.y_offset < self.image_height)
                @min(self.image_height - self.y_offset, MAX_DIMENSIONS)
            else
                self.image_height;

            const r = ScreenIntRect.fromXywh(
                self.x_offset,
                self.y_offset,
                @min(self.image_width - self.x_offset, MAX_DIMENSIONS),
                h,
            );

            self.x_offset += MAX_DIMENSIONS;
            if (self.x_offset >= self.image_width) {
                self.x_offset = 0;
                self.y_offset += MAX_DIMENSIONS;
            }

            return r;
        }

        return null;
    }
};

fn tileOffset(v: u32) f32 {
    return @as(f32, @floatFromInt(v));
}

fn strokeHairline(
    arena: Allocator,
    path: *const Path,
    paint: *const Paint,
    line_cap: tsp.LineCap,
    mask: ?SubMaskRef,
    pixmap: *SubPixmapMut,
) Allocator.Error!void {
    const clip = geom.IntSizeExt.toScreenIntRect(pixmap.size, 0, 0);
    var blitter_impl = (try pipeline.RasterPipelineBlitter.init(arena, paint, mask, pixmap)) orelse return; // nothing to do, all good
    const blitter = blitter_impl.asBlitter();
    if (paint.anti_alias) {
        scan.hairline_aa.strokePath(path, line_cap, &clip, blitter);
    } else {
        scan.hairline.strokePath(path, line_cap, &clip, blitter);
    }
}

fn fillRectIn(self: *PixmapMut, arena: Allocator, rect: Rect, paint: *const Paint, transform: Transform, mask: ?*const Mask) Allocator.Error!void {
    // TODO: we probably can use tiler for rect too
    if (transform.isIdentity() and !DrawTiler.required(self.size.width, self.size.height)) {
        // TODO: ignore rects outside the pixmap
        const clip = geom.IntSizeExt.toScreenIntRect(self.size, 0, 0);
        const submask: ?SubMaskRef = if (mask) |m| m.asSubmask() else null;
        var subpix = self.asSubpixmap();
        var blitter_impl = (try pipeline.RasterPipelineBlitter.init(arena, paint, submask, &subpix)) orelse return; // nothing to do, all good
        const blitter = blitter_impl.asBlitter();
        if (paint.anti_alias) {
            scan.fillRectAa(rect, &clip, blitter);
        } else {
            scan.fillRect(rect, &clip, blitter);
        }
    } else {
        const path = try tsp.PathBuilder.fromRect(arena, rect);
        try fillPathIn(self, arena, &path, paint, .winding, transform, mask, null);
    }
}

pub fn fillPathIn(
    self: *PixmapMut,
    arena: Allocator,
    path: *const Path,
    paint: *const Paint,
    fill_rule: FillRule,
    transform: Transform,
    mask: ?*const Mask,
    cache: ?*scan.path_aa.Cache,
) Allocator.Error!void {
    if (transform.isIdentity()) {
        // This is sort of similar to SkDraw::drawPath
        // Skip empty paths and horizontal/vertical lines.
        const path_bounds = path.bounds;
        if (isNearlyZero(path_bounds.width()) or isNearlyZero(path_bounds.height())) {
            log.warn("empty paths and horizontal/vertical lines cannot be filled", .{});
            return;
        }

        if (isTooBigForMath(path)) {
            log.warn("path coordinates are too big", .{});
            return;
        }

        // The control point bounds enclose every curve in device space.
        if (path_bounds.right <= 0 or path_bounds.bottom <= 0 or
            path_bounds.left >= @as(f32, @floatFromInt(self.size.width)) or
            path_bounds.top >= @as(f32, @floatFromInt(self.size.height))) return;

        if (DrawTiler.init(self.size.width, self.size.height)) |tiler_init| {
            var tiler = tiler_init;
            var cur: Path = path.*; // TODO: avoid cloning
            var p = paint.*;
            while (tiler.next()) |tile| {
                const ts = Transform.fromTranslate(-tileOffset(tile.x), -tileOffset(tile.y));
                cur = (try cur.transform(arena, ts)) orelse {
                    log.warn("path transformation failed", .{});
                    return;
                };
                p.shader.transform(ts);

                const clip_rect = geom.IntSizeExt.toScreenIntRect(tile.size(), 0, 0);
                var subpix = self.subpixmap(tile.toIntRect()) orelse continue; // technically unreachable
                const submask: ?SubMaskRef = if (mask) |m| m.submask(tile.toIntRect()) else null;
                var blitter_impl = (try pipeline.RasterPipelineBlitter.init(arena, &p, submask, &subpix)) orelse continue; // nothing to do, all good
                const blitter = blitter_impl.asBlitter();

                // We're ignoring "errors" here, because `fill_path` will return `None`
                // when rendering a tile that doesn't have a path on it.
                // Which is not an error in this case.
                if (p.anti_alias) {
                    try scan.path_aa.fillPath(arena, &cur, fill_rule, &clip_rect, blitter);
                } else {
                    try scan.path.fillPath(arena, &cur, fill_rule, &clip_rect, blitter);
                }

                const ts2 = Transform.fromTranslate(tileOffset(tile.x), tileOffset(tile.y));
                cur = (try cur.transform(arena, ts2)) orelse return; // technically unreachable
                p.shader.transform(ts2);
            }
        } else {
            const clip_rect = geom.IntSizeExt.toScreenIntRect(self.size, 0, 0);
            const submask: ?SubMaskRef = if (mask) |m| m.asSubmask() else null;
            var subpix = self.asSubpixmap();
            var blitter_impl = (try pipeline.RasterPipelineBlitter.init(arena, paint, submask, &subpix)) orelse return; // nothing to do, all good
            const blitter = blitter_impl.asBlitter();
            if (paint.anti_alias) {
                try scan.path_aa.fillCached(arena, path, fill_rule, &clip_rect, blitter, cache);
            } else {
                try scan.path.fillPath(arena, path, fill_rule, &clip_rect, blitter);
            }
        }
    } else {
        const tp = (try path.transform(arena, transform)) orelse {
            log.warn("path transformation failed", .{});
            return;
        };
        var p = paint.*;
        p.shader.transform(transform);
        try fillPathIn(self, arena, &tp, &p, fill_rule, Transform.identity, mask, cache);
    }
}

fn strokePathIn(
    self: *PixmapMut,
    arena: Allocator,
    path: *const Path,
    paint: *const Paint,
    stroke: *const Stroke,
    transform: Transform,
    mask: ?*const Mask,
) Allocator.Error!void {
    if (stroke.width < 0.0) {
        log.warn("negative stroke width isn't allowed", .{});
        return;
    }

    const res_scale = tsp.PathStroker.computeResolutionScale(transform);

    var dash_path: Path = undefined;
    var pth: *const Path = path;
    if (stroke.dash) |dash| {
        dash_path = (try path.dash(arena, dash, res_scale)) orelse {
            log.warn("path dashing failed", .{});
            return;
        };
        pth = &dash_path;
    }

    if (treatAsHairline(paint, stroke, transform)) |coverage| {
        var p = paint.*;
        if (coverage != 1.0 and p.blend_mode.shouldPreScaleCoverage()) {
            // This is the old technique, which we preserve for now so
            // we don't change previous results (testing)
            // the new way seems fine, its just (a tiny bit) different.
            const scale: i32 = std.math.lossyCast(i32, coverage * 256.0);
            const new_alpha: i32 = (255 * scale) >> 8;
            p.shader.applyOpacity(@as(f32, @floatFromInt(new_alpha)) / 255.0);
        }

        if (DrawTiler.init(self.size.width, self.size.height)) |tiler_init| {
            var tiler = tiler_init;
            var cur: Path = pth.*; // TODO: avoid cloning
            if (!transform.isIdentity()) {
                p.shader.transform(transform);
                cur = (try cur.transform(arena, transform)) orelse {
                    log.warn("path transformation failed", .{});
                    return;
                };
            }

            while (tiler.next()) |tile| {
                const ts = Transform.fromTranslate(-tileOffset(tile.x), -tileOffset(tile.y));
                cur = (try cur.transform(arena, ts)) orelse {
                    log.warn("path transformation failed", .{});
                    return;
                };
                p.shader.transform(ts);

                var subpix = self.subpixmap(tile.toIntRect()) orelse continue; // technically unreachable
                const submask: ?SubMaskRef = if (mask) |m| m.submask(tile.toIntRect()) else null;

                // We're ignoring "errors" here, because `stroke_hairline` will return `None`
                // when rendering a tile that doesn't have a path on it.
                // Which is not an error in this case.
                try strokeHairline(arena, &cur, &p, stroke.line_cap, submask, &subpix);

                const ts2 = Transform.fromTranslate(tileOffset(tile.x), tileOffset(tile.y));
                cur = (try cur.transform(arena, ts2)) orelse return;
                p.shader.transform(ts2);
            }
        } else {
            var subpix = self.asSubpixmap();
            const submask: ?SubMaskRef = if (mask) |m| m.asSubmask() else null;
            if (!transform.isIdentity()) {
                p.shader.transform(transform);
                // TODO: avoid clone
                const tp = (try pth.transform(arena, transform)) orelse {
                    log.warn("path transformation failed", .{});
                    return;
                };
                try strokeHairline(arena, &tp, &p, stroke.line_cap, submask, &subpix);
            } else {
                try strokeHairline(arena, pth, &p, stroke.line_cap, submask, &subpix);
            }
        }
    } else {
        const stroked = (try pth.stroke(arena, stroke.*, res_scale)) orelse {
            log.warn("path stroking failed", .{});
            return;
        };
        try fillPathIn(self, arena, &stroked, paint, .winding, transform, mask, null);
    }
}

fn drawPixmapIn(
    self: *PixmapMut,
    arena: Allocator,
    x: i32,
    y: i32,
    pixmap: PixmapRef,
    paint: *const PixmapPaint,
    transform: Transform,
    mask: ?*const Mask,
) Allocator.Error!void {
    const rect = (pixmap.size.toIntRect(x, y) orelse return).toRect();

    // TODO: SkSpriteBlitter
    // TODO: partially clipped
    // TODO: clipped out

    // Translate pattern as well as bounds.
    const patt_transform = Transform.fromTranslate(@as(f32, @floatFromInt(x)), @as(f32, @floatFromInt(y)));

    const p = Paint{
        .shader = pattern_mod.Pattern.init(
            pixmap,
            .pad, // Pad, otherwise we will get weird borders overlap.
            paint.quality,
            paint.opacity,
            patt_transform,
        ),
        .blend_mode = paint.blend_mode,
        .anti_alias = false, // Skia doesn't use it too.
        .force_hq_pipeline = false, // Pattern will use hq anyway.
        .colorspace = .linear,
    };

    try fillRectIn(self, arena, rect, &p, transform, mask);
}

pub fn mutApplyMask(self: *PixmapMut, mask: *const Mask) void {
    if (self.size.width != mask.width or self.size.height != mask.height) {
        log.warn("Pixmap and Mask are expected to have the same size", .{});
        return;
    }

    // Just a dummy.
    const pixmap_src = PixmapRef.fromBytes(&.{ 0, 0, 0, 0 }, 1, 1).?;

    var p = pipeline.RasterPipelineBuilder.init();
    p.push(.load_mask_u8);
    p.push(.load_destination);
    p.push(.destination_in);
    p.push(.store);
    var compiled = p.compile();

    const rect = geom.IntSizeExt.toScreenIntRect(self.size, 0, 0);
    var subpix = self.asSubpixmap();
    compiled.run(
        rect,
        pipeline.AAMaskCtx{},
        mask.asSubmask().maskCtx(),
        pixmap_src,
        &subpix,
    );
}

/// `PixmapMut::fill_rect`. Temporary memory comes from a short arena over `gpa`.
pub fn mutFillRect(self: *PixmapMut, gpa: Allocator, rect: Rect, paint: *const Paint, transform: Transform, mask: ?*const Mask) Allocator.Error!void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try fillRectIn(self, arena.allocator(), rect, paint, transform, mask);
}

/// `PixmapMut::fill_path`. Temporary memory comes from a short arena over `gpa`.
pub fn mutFillPath(self: *PixmapMut, gpa: Allocator, path: *const Path, paint: *const Paint, fill_rule: FillRule, transform: Transform, mask: ?*const Mask) Allocator.Error!void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try fillPathIn(self, arena.allocator(), path, paint, fill_rule, transform, mask, null);
}

/// `PixmapMut::stroke_path`. Temporary memory comes from a short arena over `gpa`.
pub fn mutStrokePath(self: *PixmapMut, gpa: Allocator, path: *const Path, paint: *const Paint, stroke: *const Stroke, transform: Transform, mask: ?*const Mask) Allocator.Error!void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try strokePathIn(self, arena.allocator(), path, paint, stroke, transform, mask);
}

/// `PixmapMut::draw_pixmap`. Temporary memory comes from a short arena over `gpa`.
pub fn mutDrawPixmap(self: *PixmapMut, gpa: Allocator, x: i32, y: i32, pixmap: PixmapRef, paint: *const PixmapPaint, transform: Transform, mask: ?*const Mask) Allocator.Error!void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try drawPixmapIn(self, arena.allocator(), x, y, pixmap, paint, transform, mask);
}

/// `Pixmap::fill_rect`.
pub fn pixmapFillRect(self: *Pixmap, gpa: Allocator, rect: Rect, paint: *const Paint, transform: Transform, mask: ?*const Mask) Allocator.Error!void {
    var m = self.asMut();
    try mutFillRect(&m, gpa, rect, paint, transform, mask);
}

/// `Pixmap::fill_path`.
pub fn pixmapFillPath(self: *Pixmap, gpa: Allocator, path: *const Path, paint: *const Paint, fill_rule: FillRule, transform: Transform, mask: ?*const Mask) Allocator.Error!void {
    var m = self.asMut();
    try mutFillPath(&m, gpa, path, paint, fill_rule, transform, mask);
}

/// `Pixmap::stroke_path`.
pub fn pixmapStrokePath(self: *Pixmap, gpa: Allocator, path: *const Path, paint: *const Paint, stroke: *const Stroke, transform: Transform, mask: ?*const Mask) Allocator.Error!void {
    var m = self.asMut();
    try mutStrokePath(&m, gpa, path, paint, stroke, transform, mask);
}

/// `Pixmap::draw_pixmap`.
pub fn pixmapDrawPixmap(self: *Pixmap, gpa: Allocator, x: i32, y: i32, pixmap: PixmapRef, paint: *const PixmapPaint, transform: Transform, mask: ?*const Mask) Allocator.Error!void {
    var m = self.asMut();
    try mutDrawPixmap(&m, gpa, x, y, pixmap, paint, transform, mask);
}

/// `Pixmap::apply_mask`.
pub fn pixmapApplyMask(self: *Pixmap, mask: *const Mask) void {
    var m = self.asMut();
    mutApplyMask(&m, mask);
}

test "draw tiler skip" {
    try std.testing.expect(DrawTiler.init(100, 500) == null);
}

test "draw tiler horizontal" {
    const max_dim = DrawTiler.MAX_DIMENSIONS;
    var iter = DrawTiler.init(10000, 500).?;
    try std.testing.expectEqualDeep(ScreenIntRect.fromXywh(0, 0, max_dim, 500), iter.next());
    try std.testing.expectEqualDeep(ScreenIntRect.fromXywh(max_dim, 0, 10000 - max_dim, 500), iter.next());
    try std.testing.expect(iter.next() == null);
}

test "draw tiler vertical" {
    const max_dim = DrawTiler.MAX_DIMENSIONS;
    var iter = DrawTiler.init(500, 10000).?;
    try std.testing.expectEqualDeep(ScreenIntRect.fromXywh(0, 0, 500, max_dim), iter.next());
    try std.testing.expectEqualDeep(ScreenIntRect.fromXywh(0, max_dim, 500, 10000 - max_dim), iter.next());
    try std.testing.expect(iter.next() == null);
}

test "draw tiler rect" {
    const max_dim = DrawTiler.MAX_DIMENSIONS;
    var iter = DrawTiler.init(10000, 10000).?;
    // Row 1
    try std.testing.expectEqualDeep(ScreenIntRect.fromXywh(0, 0, max_dim, max_dim), iter.next());
    try std.testing.expectEqualDeep(ScreenIntRect.fromXywh(max_dim, 0, 10000 - max_dim, max_dim), iter.next());
    // Row 2
    try std.testing.expectEqualDeep(ScreenIntRect.fromXywh(0, max_dim, max_dim, 10000 - max_dim), iter.next());
    try std.testing.expectEqualDeep(ScreenIntRect.fromXywh(max_dim, max_dim, 10000 - max_dim, 10000 - max_dim), iter.next());
    try std.testing.expect(iter.next() == null);
}
