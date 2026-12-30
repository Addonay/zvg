//! Port of tiny-skia/src/scan/hairline.rs: non-antialiased hairlines (strokes
//! thinner than a pixel). Curves are cut into short lines, and each line is
//! walked pixel by pixel into `blitH` calls.

const std = @import("std");

const path_mod = @import("../../path/root.zig");
const Path = path_mod.Path;
const Point = path_mod.Point;
const PathSegment = path_mod.PathSegment;
const PathVerb = path_mod.PathVerb;
const Rect = path_mod.Rect;
const IntRect = path_mod.IntRect;

const stroker = @import("../../path/stroker.zig");
const LineCap = stroker.LineCap;

const pg = @import("../../path/path_geometry.zig");
const rpg = @import("../path_geometry.zig");

const fixed_point = @import("../fixed_point.zig");
const line_clipper = @import("../line_clipper.zig");

const blitter_mod = @import("../blitter.zig");
const Blitter = blitter_mod.Blitter;

const geom = @import("../geom.zig");
const ScreenIntRect = geom.ScreenIntRect;

const FLOAT_PI: f32 = 3.14159265;

/// Draws one polyline into the blitter. `clip` is null when the points are
/// already known to be inside the clip.
pub const LineProc = *const fn (points: []const Point, clip: ?*const ScreenIntRect, blitter: Blitter) void;

const MAX_CUBIC_SUBDIVIDE_LEVEL: u8 = 9;
const MAX_QUAD_SUBDIVIDE_LEVEL: u8 = 5;

/// Strokes `path` as hairlines into `blitter`, clipped to `clip`.
pub fn strokePath(
    path: *const Path,
    line_cap: LineCap,
    clip: *const ScreenIntRect,
    blitter: Blitter,
) void {
    strokePathImpl(path, line_cap, clip, hairLineRgn, blitter);
}

fn hairLineRgn(points: []const Point, clip: ?*const ScreenIntRect, blitter: Blitter) void {
    const max: f32 = 32767.0;
    const fixed_bounds = Rect.fromLtrb(-max, -max, max, max).?;

    const clip_bounds: ?Rect = if (clip) |c| c.toRect() else null;

    for (0..points.len - 1) |i| {
        var pts: [2]Point = .{ .{ .x = 0, .y = 0 }, .{ .x = 0, .y = 0 } };

        // We have to pre-clip the line to fit in a Fixed, so we just chop the line.
        if (!line_clipper.intersect(&.{ points[i], points[i + 1] }, &fixed_bounds, &pts)) {
            continue;
        }

        if (clip_bounds) |*cb| {
            const tmp = pts;
            // Perform a clip in scalar space, so we catch huge values which might
            // be missed after we convert to FDot6 (overflow).
            if (!line_clipper.intersect(&tmp, cb, &pts)) {
                continue;
            }
        }

        var x0 = fixed_point.fdot6.fromF32(pts[0].x);
        var y0 = fixed_point.fdot6.fromF32(pts[0].y);
        var x1 = fixed_point.fdot6.fromF32(pts[1].x);
        var y1 = fixed_point.fdot6.fromF32(pts[1].y);

        std.debug.assert(fixed_point.fdot6.canConvertToFdot16(x0));
        std.debug.assert(fixed_point.fdot6.canConvertToFdot16(y0));
        std.debug.assert(fixed_point.fdot6.canConvertToFdot16(x1));
        std.debug.assert(fixed_point.fdot6.canConvertToFdot16(y1));

        const dx = x1 - x0;
        const dy = y1 - y0;

        if (@abs(dx) > @abs(dy)) {
            // mostly horizontal

            if (x0 > x1) {
                // we want to go left-to-right
                std.mem.swap(i32, &x0, &x1);
                std.mem.swap(i32, &y0, &y1);
            }

            var ix0 = fixed_point.fdot6.round(x0);
            const ix1 = fixed_point.fdot6.round(x1);
            if (ix0 == ix1) {
                // too short to draw
                continue;
            }

            const slope = fixed_point.fdot16.div(dy, dx);
            var start_y = fixed_point.fdot6.toFdot16(y0) + ((slope * ((32 - x0) & 63)) >> 6);

            // In some cases, probably due to precision/rounding issues,
            // `start_y` can become equal to the image height,
            // which will lead to panic, because we would be accessing pixels outside
            // the current memory buffer.
            // This is tiny-skia specific issue. Skia handles this part differently.
            const max_y: i32 = if (clip_bounds) |cb|
                fixed_point.fdot16.fromF32(cb.bottom)
            else
                std.math.maxInt(i32);

            std.debug.assert(ix0 < ix1);
            while (true) {
                if (ix0 >= 0 and start_y >= 0 and start_y < max_y) {
                    blitter.blitH(@bitCast(ix0), @bitCast(start_y >> 16), 1);
                }

                start_y += slope;
                ix0 += 1;
                if (ix0 >= ix1) {
                    break;
                }
            }
        } else {
            // mostly vertical

            if (y0 > y1) {
                // we want to go top-to-bottom
                std.mem.swap(i32, &x0, &x1);
                std.mem.swap(i32, &y0, &y1);
            }

            var iy0 = fixed_point.fdot6.round(y0);
            const iy1 = fixed_point.fdot6.round(y1);
            if (iy0 == iy1) {
                // too short to draw
                continue;
            }

            const slope = fixed_point.fdot16.div(dx, dy);
            var start_x = fixed_point.fdot6.toFdot16(x0) + ((slope * ((32 - y0) & 63)) >> 6);

            std.debug.assert(iy0 < iy1);
            while (true) {
                if (start_x >= 0 and iy0 >= 0) {
                    blitter.blitH(@bitCast(start_x >> 16), @bitCast(iy0), 1);
                }

                start_x += slope;
                iy0 += 1;
                if (iy0 >= iy1) {
                    break;
                }
            }
        }
    }
}

/// Walks the path and calls `line_proc` for each piece of it. Caps are added
/// when `line_cap` is not butt.
pub fn strokePathImpl(
    path: *const Path,
    line_cap: LineCap,
    clip: *const ScreenIntRect,
    line_proc: LineProc,
    blitter: Blitter,
) void {
    var inset_clip: ?IntRect = null;
    var outset_clip: ?IntRect = null;

    {
        const cap_out: f32 = if (line_cap == .butt) 1.0 else 2.0;
        const outset = path.bounds.outset(cap_out, cap_out) orelse return;
        const ibounds = outset.roundOut() orelse return;
        if (clip.toIntRect().intersect(ibounds) == null) {
            return;
        }

        if (!clip.toIntRect().contains(ibounds)) {
            // We now cache two scalar rects, to use for culling per-segment (e.g. cubic).
            // Since we're hairlining, the "bounds" of the control points isn't necessarily the
            // limit of where a segment can draw (it might draw up to 1 pixel beyond in aa-hairs).
            //
            // Compute the pt-bounds per segment is easy, so we do that, and then inversely adjust
            // the culling bounds so we can just do a straight compare per segment.
            //
            // insetClip is use for quick-accept (i.e. the segment is not clipped), so we inset
            // it from the clip-bounds (since segment bounds can be off by 1).
            //
            // outsetClip is used for quick-reject (i.e. the segment is entirely outside), so we
            // outset it from the clip-bounds.
            outset_clip = clip.toIntRect().makeOutset(1, 1) orelse return;
            inset_clip = clip.toIntRect().inset(1, 1) orelse return;
        }
    }

    const clip_opt: ?*const ScreenIntRect = clip;
    var prev_verb: PathVerb = .move;
    var first_pt: Point = .{ .x = 0, .y = 0 };
    var last_pt: Point = .{ .x = 0, .y = 0 };

    var iter = path.segments();
    while (iter.next()) |segment| {
        const verb = iter.currVerb();
        const next_verb = iter.nextVerb();
        var last_pt2: Point = undefined;
        switch (segment) {
            .move_to => |p| {
                first_pt = p;
                last_pt = p;
                last_pt2 = p;
            },
            .line_to => |p| {
                var points: [2]Point = .{ last_pt, p };
                if (line_cap != .butt) {
                    extendPts(line_cap, prev_verb, next_verb, &points);
                }

                line_proc(&points, clip_opt, blitter);
                last_pt = p;
                last_pt2 = points[0];
            },
            .quad_to => |pts| {
                var points: [3]Point = .{ last_pt, pts[0], pts[1] };
                if (line_cap != .butt) {
                    extendPts(line_cap, prev_verb, next_verb, &points);
                }

                hairQuad(
                    &points,
                    clip_opt,
                    inset_clip,
                    outset_clip,
                    computeQuadLevel(&points),
                    line_proc,
                    blitter,
                );

                last_pt = pts[1];
                last_pt2 = points[0];
            },
            .cubic_to => |pts| {
                var points: [4]Point = .{ last_pt, pts[0], pts[1], pts[2] };
                if (line_cap != .butt) {
                    extendPts(line_cap, prev_verb, next_verb, &points);
                }

                hairCubic(
                    &points,
                    clip_opt,
                    inset_clip,
                    outset_clip,
                    line_proc,
                    blitter,
                );

                last_pt = pts[2];
                last_pt2 = points[0];
            },
            .close => {
                var points: [2]Point = .{ last_pt, first_pt };
                if (line_cap != .butt and prev_verb == .move) {
                    // cap moveTo/close to match svg expectations for degenerate segments
                    extendPts(line_cap, prev_verb, next_verb, &points);
                }
                line_proc(&points, clip_opt, blitter);
                last_pt2 = points[0];
            },
        }

        if (line_cap != .butt) {
            if (prev_verb == .move and (verb == .line or verb == .quad or verb == .cubic)) {
                first_pt = last_pt2; // the curve moved the initial point, so close to it instead
            }

            prev_verb = verb;
        }
    }
}

fn sub(a: Point, b: Point) Point {
    return .{ .x = a.x - b.x, .y = a.y - b.y };
}

/// Extend the points in the direction of the starting or ending tangent by 1/2 unit to
/// account for a round or square cap.
///
/// If there's no distance between the end point and
/// the control point, use the next control point to create a tangent. If the curve
/// is degenerate, move the cap out 1/2 unit horizontally.
fn extendPts(
    line_cap: LineCap,
    prev_verb: PathVerb,
    next_verb: ?PathVerb,
    points: []Point,
) void {
    std.debug.assert(points.len != 0); // TODO: use non-zero slice
    std.debug.assert(line_cap != .butt);

    // The area of a circle is PI*R*R. For a unit circle, R=1/2, and the cap covers half of that.
    const cap_outset: f32 = if (line_cap == .square) 0.5 else FLOAT_PI / 8.0;
    if (prev_verb == .move) {
        const first = points[0];
        var offset: usize = 0;
        var controls: usize = points.len - 1;
        var tangent: Point = undefined;
        while (true) {
            offset += 1;
            tangent = sub(first, points[offset]);

            if (!tangent.isZero()) {
                break;
            }

            controls -= 1;
            if (controls == 0) {
                break;
            }
        }

        if (tangent.isZero()) {
            tangent = .{ .x = 1.0, .y = 0.0 };
            controls = points.len - 1; // If all points are equal, move all but one.
        } else {
            _ = tangent.normalize();
        }

        offset = 0;
        while (true) {
            // If the end point and control points are equal, loop to move them in tandem.
            points[offset].x += tangent.x * cap_outset;
            points[offset].y += tangent.y * cap_outset;

            offset += 1;
            controls += 1;
            if (controls >= points.len) {
                break;
            }
        }
    }

    if (next_verb == null or next_verb.? == .move or next_verb.? == .close) {
        const last = points[points.len - 1];
        var offset: usize = points.len - 1;
        var controls: usize = points.len - 1;
        var tangent: Point = undefined;
        while (true) {
            offset -= 1;
            tangent = sub(last, points[offset]);

            if (!tangent.isZero()) {
                break;
            }

            controls -= 1;
            if (controls == 0) {
                break;
            }
        }

        if (tangent.isZero()) {
            tangent = .{ .x = -1.0, .y = 0.0 };
            controls = points.len - 1;
        } else {
            _ = tangent.normalize();
        }

        offset = points.len - 1;
        while (true) {
            points[offset].x += tangent.x * cap_outset;
            points[offset].y += tangent.y * cap_outset;

            offset -= 1;
            controls += 1;
            if (controls >= points.len) {
                break;
            }
        }
    }
}

fn hairQuad(
    points: *const [3]Point,
    clip_in: ?*const ScreenIntRect,
    inset_clip: ?IntRect,
    outset_clip: ?IntRect,
    level: u8,
    line_proc: LineProc,
    blitter: Blitter,
) void {
    var clip = clip_in;
    if (inset_clip) |ic| {
        std.debug.assert(outset_clip != null);
        const inset_rect = ic.toRect();
        const outset_rect = (outset_clip orelse return).toRect();

        const bounds = computeNocheckQuadBounds(points) orelse return;
        if (!geometricOverlap(outset_rect, bounds)) {
            return; // nothing to do
        } else if (geometricContains(inset_rect, bounds)) {
            clip = null;
        }
    }

    hairQuad2(points, clip, level, line_proc, blitter);
}

fn computeNocheckQuadBounds(points: *const [3]Point) ?Rect {
    for (points) |p| if (!p.isFinite()) return null;

    var min = points[0].toF32x2();
    var max = min;
    for (1..3) |i| {
        const pair = points[i].toF32x2();
        min = @min(min, pair);
        max = @max(max, pair);
    }

    return Rect.fromLtrb(min[0], min[1], max[0], max[1]);
}

fn geometricOverlap(a: Rect, b: Rect) bool {
    return a.left < b.right and b.left < a.right and a.top < b.bottom and b.top < a.bottom;
}

fn geometricContains(outer: Rect, inner: Rect) bool {
    return inner.right <= outer.right and
        inner.left >= outer.left and
        inner.bottom <= outer.bottom and
        inner.top >= outer.top;
}

fn hairQuad2(
    points: *const [3]Point,
    clip: ?*const ScreenIntRect,
    level: u8,
    line_proc: LineProc,
    blitter: Blitter,
) void {
    std.debug.assert(level <= MAX_QUAD_SUBDIVIDE_LEVEL); // TODO: to type

    const coeff = pg.QuadCoeff.fromPoints(points);

    const MAX_POINTS: usize = (1 << MAX_QUAD_SUBDIVIDE_LEVEL) + 1;
    const lines: usize = @as(usize, 1) << @intCast(level);
    std.debug.assert(lines < MAX_POINTS);

    var tmp: [MAX_POINTS]Point = undefined;
    @memset(&tmp, .{ .x = 0, .y = 0 });
    tmp[0] = points[0];

    var t: @Vector(2, f32) = @splat(0);
    const dt: @Vector(2, f32) = @splat(1.0 / @as(f32, @floatFromInt(lines)));
    for (1..lines) |i| {
        t = t + dt;
        const v = (coeff.a * t + coeff.b) * t + coeff.c;
        tmp[i] = Point.fromXy(v[0], v[1]);
    }

    tmp[lines] = points[2];
    line_proc(tmp[0 .. lines + 1], clip, blitter);
}

fn computeQuadLevel(points: *const [3]Point) u8 {
    const d = computeIntQuadDist(points);
    // Quadratics approach the line connecting their start and end points
    // 4x closer with each subdivision, so we compute the number of
    // subdivisions to be the minimum need to get that distance to be less
    // than a pixel.
    var level: u32 = (33 - @as(u32, @clz(d))) >> 1;
    // sanity check on level (from the previous version)
    if (level > MAX_QUAD_SUBDIVIDE_LEVEL) {
        level = MAX_QUAD_SUBDIVIDE_LEVEL;
    }

    return @intCast(level);
}

fn computeIntQuadDist(points: *const [3]Point) u32 {
    // compute the vector between the control point ([1]) and the middle of the
    // line connecting the start and end ([0] and [2])
    const dx = @abs(((points[0].x + points[2].x) * 0.5) - points[1].x);
    const dy = @abs(((points[0].y + points[2].y) * 0.5) - points[1].y);

    // convert to whole pixel values (use ceiling to be conservative).
    // assign to unsigned so we can safely add 1/2 of the smaller and still fit in
    // u32, since T::saturate_from() returns 31 bits at most.
    const idx: u32 = @bitCast(std.math.lossyCast(i32, @ceil(dx)));
    const idy: u32 = @bitCast(std.math.lossyCast(i32, @ceil(dy)));

    // use the cheap approx for distance
    if (idx > idy) {
        return idx + (idy >> 1);
    } else {
        return idy + (idx >> 1);
    }
}

fn hairCubic(
    points: *const [4]Point,
    clip_in: ?*const ScreenIntRect,
    inset_clip: ?IntRect,
    outset_clip: ?IntRect,
    line_proc: LineProc,
    blitter: Blitter,
) void {
    var clip = clip_in;
    if (inset_clip) |ic| {
        std.debug.assert(outset_clip != null);
        const inset_rect = ic.toRect();
        const outset_rect = (outset_clip orelse return).toRect();

        const bounds = computeNocheckCubicBounds(points) orelse return;
        if (!geometricOverlap(outset_rect, bounds)) {
            return; // noting to do
        } else if (geometricContains(inset_rect, bounds)) {
            clip = null;
        }
    }

    if (quickCubicNicenessCheck(points)) {
        hairCubic2(points, clip, line_proc, blitter);
    } else {
        var tmp: [13]Point = undefined;
        @memset(&tmp, .{ .x = 0, .y = 0 });
        var t_values = pg.newTValues();

        const count = rpg.chopCubicAtMaxCurvature(points, &t_values, &tmp);
        for (0..count) |i| {
            const offset = i * 3;
            const new_points: [4]Point = tmp[offset..][0..4].*;
            hairCubic2(&new_points, clip, line_proc, blitter);
        }
    }
}

fn computeNocheckCubicBounds(points: *const [4]Point) ?Rect {
    for (points) |p| if (!p.isFinite()) return null;

    var min = points[0].toF32x2();
    var max = min;
    for (1..4) |i| {
        const pair = points[i].toF32x2();
        min = @min(min, pair);
        max = @max(max, pair);
    }

    return Rect.fromLtrb(min[0], min[1], max[0], max[1]);
}

// The off-curve points are "inside" the limits of the on-curve points.
fn quickCubicNicenessCheck(points: *const [4]Point) bool {
    return lt90(points[1], points[0], points[3]) and
        lt90(points[2], points[0], points[3]) and
        lt90(points[1], points[3], points[0]) and
        lt90(points[2], points[3], points[0]);
}

fn lt90(p0: Point, pivot: Point, p2: Point) bool {
    return sub(p0, pivot).dot(sub(p2, pivot)) >= 0.0;
}

fn hairCubic2(
    points: *const [4]Point,
    clip: ?*const ScreenIntRect,
    line_proc: LineProc,
    blitter: Blitter,
) void {
    const lines = computeCubicSegments(points);
    std.debug.assert(lines > 0);
    if (lines == 1) {
        line_proc(&.{ points[0], points[3] }, clip, blitter);
        return;
    }

    const coeff = pg.CubicCoeff.fromPoints(points);

    const MAX_POINTS: usize = (1 << MAX_CUBIC_SUBDIVIDE_LEVEL) + 1;
    std.debug.assert(lines < MAX_POINTS);
    var tmp: [MAX_POINTS]Point = undefined;
    @memset(&tmp, .{ .x = 0, .y = 0 });

    const dt: @Vector(2, f32) = @splat(1.0 / @as(f32, @floatFromInt(lines)));
    var t: @Vector(2, f32) = @splat(0);

    tmp[0] = points[0];
    for (1..lines) |i| {
        t = t + dt;
        tmp[i] = Point.fromF32x2(((coeff.a * t + coeff.b) * t + coeff.c) * t + coeff.d);
    }

    var all_finite = true;
    for (tmp) |p| {
        if (!p.isFinite()) {
            all_finite = false;
            break;
        }
    }
    if (all_finite) {
        tmp[lines] = points[3];
        line_proc(tmp[0 .. lines + 1], clip, blitter);
    } else {
        // else some point(s) are non-finite, so don't draw
    }
}

fn computeCubicSegments(points: *const [4]Point) usize {
    const p0 = points[0].toF32x2();
    const p1 = points[1].toF32x2();
    const p2 = points[2].toF32x2();
    const p3 = points[3].toF32x2();

    const one_third: @Vector(2, f32) = @splat(1.0 / 3.0);
    const two_third: @Vector(2, f32) = @splat(2.0 / 3.0);

    const p13 = one_third * p3 + two_third * p0;
    const p23 = one_third * p0 + two_third * p3;

    const diff = @reduce(.Max, @max(@abs(p1 - p13), @abs(p2 - p23)));
    var tol: f32 = 1.0 / 8.0;

    for (0..MAX_CUBIC_SUBDIVIDE_LEVEL) |i| {
        if (diff < tol) {
            return @as(usize, 1) << @intCast(i);
        }

        tol *= 4.0;
    }

    return @as(usize, 1) << MAX_CUBIC_SUBDIVIDE_LEVEL;
}
