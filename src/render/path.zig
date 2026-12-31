//! Port of resvg/crates/resvg/src/path.rs: fills and strokes of paths, with
//! solid colours, gradients and patterns.
const std = @import("std");
const Allocator = std.mem.Allocator;
const raster = @import("../raster/root.zig");
const pathlib = @import("../path/root.zig");
const tree = @import("../tree.zig");
const root = @import("root.zig");

const Transform = pathlib.Transform;

/// `opacity.to_u8()` in strict-num: rounds to the nearest of 256 steps.
fn toU8(v: f32) u8 {
    return std.math.lossyCast(u8, v * 255.0 + 0.5);
}

pub fn render(ctx: *const root.Context, path: *const tree.Path, blend_mode: raster.BlendMode, transform: Transform, pixmap: *raster.PixmapMut) Allocator.Error!void {
    if (!path.visible) return;

    if (path.paint_order == .fill_and_stroke) {
        _ = try fillPath(ctx, path, blend_mode, transform, pixmap);
        _ = try strokePath(ctx, path, blend_mode, transform, pixmap);
    } else {
        _ = try strokePath(ctx, path, blend_mode, transform, pixmap);
        _ = try fillPath(ctx, path, blend_mode, transform, pixmap);
    }
}

pub fn fillPath(ctx: *const root.Context, path: *const tree.Path, blend_mode: raster.BlendMode, transform: Transform, pixmap: *raster.PixmapMut) Allocator.Error!?void {
    const fill = path.fill orelse return null;

    // Horizontal and vertical lines cannot be filled. Skip.
    if (path.data.bounds.width() == 0.0 or path.data.bounds.height() == 0.0) return null;

    const rule: raster.FillRule = switch (fill.rule) {
        .non_zero => .winding,
        .even_odd => .even_odd,
    };

    var arena: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pattern_pixmap: ?raster.Pixmap = null;
    defer if (pattern_pixmap) |*p| p.deinit(ctx.gpa);

    var paint = raster.Paint.default;
    switch (fill.paint) {
        .color => |c| {
            paint.setColorRgba8(c.red, c.green, c.blue, toU8(fill.opacity));
        },
        .linear_gradient => |lg| {
            paint.shader = (try convertLinearGradient(a, lg, fill.opacity)) orelse return null;
        },
        .radial_gradient => |rg| {
            paint.shader = (try convertRadialGradient(a, rg, fill.opacity)) orelse return null;
        },
        .pattern => |pattern| {
            const patt = (try renderPatternPixmap(ctx, pattern, transform)) orelse return null;

            pattern_pixmap = patt.pixmap;
            paint.shader = raster.Pattern.init(
                pattern_pixmap.?.asRef(),
                .repeat,
                .bicubic,
                fill.opacity,
                patt.transform,
            );
        },
    }
    paint.anti_alias = path.rendering_mode.useShapeAntialiasing();
    paint.blend_mode = blend_mode;

    try @import("../raster/painter.zig").fillPathIn(pixmap, a, path.data, &paint, rule, transform, null, ctx.coverage);
    return {};
}

fn strokePath(ctx: *const root.Context, path: *const tree.Path, blend_mode: raster.BlendMode, transform: Transform, pixmap: *raster.PixmapMut) Allocator.Error!?void {
    const stroke = path.stroke orelse return null;

    var arena: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var pattern_pixmap: ?raster.Pixmap = null;
    defer if (pattern_pixmap) |*p| p.deinit(ctx.gpa);

    var paint = raster.Paint.default;
    switch (stroke.paint) {
        .color => |c| {
            paint.setColorRgba8(c.red, c.green, c.blue, toU8(stroke.opacity));
        },
        .linear_gradient => |lg| {
            paint.shader = (try convertLinearGradient(a, lg, stroke.opacity)) orelse return null;
        },
        .radial_gradient => |rg| {
            paint.shader = (try convertRadialGradient(a, rg, stroke.opacity)) orelse return null;
        },
        .pattern => |pattern| {
            const patt = (try renderPatternPixmap(ctx, pattern, transform)) orelse return null;

            pattern_pixmap = patt.pixmap;
            paint.shader = raster.Pattern.init(
                pattern_pixmap.?.asRef(),
                .repeat,
                .bicubic,
                stroke.opacity,
                patt.transform,
            );
        },
    }
    paint.anti_alias = path.rendering_mode.useShapeAntialiasing();
    paint.blend_mode = blend_mode;

    const ts_stroke = try stroke.toPathStroke(a);
    try pixmap.strokePath(ctx.gpa, path.data, &paint, &ts_stroke, transform, null);

    return {};
}

pub fn convertLinearGradient(arena: Allocator, gradient: *const tree.LinearGradient, opacity: f32) Allocator.Error!?raster.Shader {
    const base = try convertBaseGradient(arena, &gradient.base, opacity);

    return raster.LinearGradient.init(
        arena,
        .{ .x = gradient.x1, .y = gradient.y1 },
        .{ .x = gradient.x2, .y = gradient.y2 },
        base.stops,
        base.mode,
        gradient.base.transform,
    );
}

fn convertRadialGradient(arena: Allocator, gradient: *const tree.RadialGradient, opacity: f32) Allocator.Error!?raster.Shader {
    const base = try convertBaseGradient(arena, &gradient.base, opacity);

    return raster.RadialGradient.init(
        arena,
        .{ .x = gradient.fx, .y = gradient.fy },
        gradient.fr,
        .{ .x = gradient.cx, .y = gradient.cy },
        gradient.r,
        base.stops,
        base.mode,
        gradient.base.transform,
    );
}

/// A colour stop: the offset and the colour, before they become a `GradientStop`.
const StopPoint = struct {
    offset: f32,
    color: raster.Color,
};

const BaseGradient = struct {
    mode: raster.SpreadMode,
    stops: []raster.GradientStop,
};

fn convertBaseGradient(arena: Allocator, gradient: *const tree.BaseGradient, opacity: f32) Allocator.Error!BaseGradient {
    const mode: raster.SpreadMode = switch (gradient.spread_method) {
        .pad => .pad,
        .reflect => .reflect,
        .repeat => .repeat,
    };

    var points: std.ArrayList(StopPoint) = .empty;
    try points.ensureTotalCapacity(arena, gradient.stops.len);
    for (gradient.stops) |stop| {
        const alpha = stop.opacity * opacity;
        const color = raster.Color.fromRgba8(
            stop.color.red,
            stop.color.green,
            stop.color.blue,
            toU8(alpha),
        );
        try points.append(arena, .{ .offset = stop.offset, .color = color });
    }

    var final_points: []const StopPoint = points.items;
    if (gradient.color_interpolation == .linear_rgb) {
        final_points = try linearRgbStops(arena, points.items);
    }

    const stops = try arena.alloc(raster.GradientStop, final_points.len);
    for (final_points, stops) |p, *out| {
        out.* = raster.GradientStop.init(p.offset, p.color);
    }

    return .{ .mode = mode, .stops = stops };
}

/// Linear-RGB gradients are approximated with extra stops, split until the
/// sRGB midpoint is close enough to the linear one.
fn linearRgbStops(arena: Allocator, stops: []const StopPoint) Allocator.Error![]StopPoint {
    const MAX_DEPTH: u8 = 8;
    const TOLERANCE: f32 = 0.5 / 255.0;

    const Rgba = [4]f32;

    const Seg = struct {
        a: Rgba,
        b: Rgba,
        pos_a: f32,
        pos_b: f32,
    };

    const Helpers = struct {
        fn mix(a: Rgba, b: Rgba, t: f32) Rgba {
            var out: Rgba = undefined;
            for (0..4) |i| {
                out[i] = a[i] + (b[i] - a[i]) * t;
            }
            return out;
        }

        fn toLinear(c: Rgba) Rgba {
            const f = struct {
                fn f(v: f32) f32 {
                    if (v <= 0.04045) {
                        return v / 12.92;
                    } else {
                        return std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
                    }
                }
            }.f;
            return .{ f(c[0]), f(c[1]), f(c[2]), c[3] };
        }

        fn toSrgb(c: Rgba) Rgba {
            const inv_gamma: f32 = 1.0 / gamma;
            const f = struct {
                fn f(v: f32, inv: f32) f32 {
                    if (v <= 0.0031308) {
                        return v * 12.92;
                    } else {
                        return 1.055 * std.math.pow(f32, v, inv) - 0.055;
                    }
                }
            }.f;
            return .{ f(c[0], inv_gamma), f(c[1], inv_gamma), f(c[2], inv_gamma), c[3] };
        }

        const gamma: f32 = 2.4;

        fn split(
            ar: Allocator,
            out: *std.ArrayList(StopPoint),
            seg: Seg,
            t0: f32,
            c0: Rgba,
            t1: f32,
            c1: Rgba,
            depth: u8,
        ) Allocator.Error!void {
            const t = (t0 + t1) / 2.0;
            const exact = toSrgb(mix(seg.a, seg.b, t));
            const approx = mix(c0, c1, 0.5);
            const close = for (0..3) |i| {
                if (!(@abs(exact[i] - approx[i]) <= TOLERANCE)) break false;
            } else true;
            if (close or depth == MAX_DEPTH) return;

            try split(ar, out, seg, t0, c0, t, exact, depth + 1);
            if (raster.Color.fromRgba(exact[0], exact[1], exact[2], exact[3])) |color| {
                try out.append(ar, .{ .offset = seg.pos_a + (seg.pos_b - seg.pos_a) * t, .color = color });
            }
            try split(ar, out, seg, t, exact, t1, c1, depth + 1);
        }
    };

    const rgba = struct {
        fn f(c: raster.Color) Rgba {
            return .{ c.r, c.g, c.b, c.a };
        }
    }.f;

    var out: std.ArrayList(StopPoint) = .empty;
    try out.ensureTotalCapacity(arena, stops.len);

    var i: usize = 0;
    while (i + 1 < stops.len) : (i += 1) {
        const p0 = stops[i];
        const p1 = stops[i + 1];
        const c0 = rgba(p0.color);
        const c1 = rgba(p1.color);
        try out.append(arena, p0);
        if (p0.offset < p1.offset) {
            const seg: Seg = .{
                .a = Helpers.toLinear(c0),
                .b = Helpers.toLinear(c1),
                .pos_a = p0.offset,
                .pos_b = p1.offset,
            };
            try Helpers.split(arena, &out, seg, 0.0, c0, 1.0, c1, 0);
        }
    }
    if (stops.len > 0) try out.append(arena, stops[stops.len - 1]);

    return out.items;
}

/// The most pixels a pattern's tile may have (256 MB). Sizes come from the file.
const MAX_TILE: u32 = 1 << 26;

const PatternPixmap = struct {
    pixmap: raster.Pixmap,
    transform: Transform,
};

/// Draws the pattern's content into a pixmap of its own size on screen, to be
/// repeated by a shader. The caller owns the pixmap.
fn renderPatternPixmap(ctx: *const root.Context, pattern: *const tree.Pattern, transform: Transform) Allocator.Error!?PatternPixmap {
    const scale = transform.preConcat(pattern.transform).getScale();
    var sx = scale[0];
    var sy = scale[1];

    const rect = pattern.rect;
    var img_w = std.math.lossyCast(u32, @round(rect.width() * sx));
    var img_h = std.math.lossyCast(u32, @round(rect.height() * sy));
    if (img_w == 0 or img_h == 0) return null;

    if (@as(u64, img_w) * img_h > MAX_TILE) {
        // A tile this big hardly repeats where it can be seen: keep its beginning.
        img_w = @min(img_w, @max(1 << 13, MAX_TILE / img_h));
        img_h = @min(img_h, MAX_TILE / img_w);
    } else {
        sx = @as(f32, @floatFromInt(img_w)) / rect.width();
        sy = @as(f32, @floatFromInt(img_h)) / rect.height();
    }

    var pixmap = (try raster.Pixmap.init(ctx.gpa, img_w, img_h)) orelse return null;
    const scale_ts = Transform.fromScale(sx, sy);
    const needed = pathlib.IntRect.fromXywh(0, 0, img_w, img_h) orelse {
        pixmap.deinit(ctx.gpa);
        return null;
    };
    const sub_ctx: root.Context = .{
        .gpa = ctx.gpa,
        .max_bbox = ctx.max_bbox,
        .needed_bbox = needed,
    };
    {
        var pixmap_mut = pixmap.asMut();
        root.renderNodes(&sub_ctx, &pattern.root, scale_ts, &pixmap_mut) catch |err| {
            pixmap.deinit(ctx.gpa);
            return err;
        };
    }

    var ts: Transform = .identity;
    ts = ts.preConcat(pattern.transform);
    ts = ts.preTranslate(rect.x(), rect.y());
    ts = ts.preScale(1.0 / sx, 1.0 / sy);

    return .{ .pixmap = pixmap, .transform = ts };
}
