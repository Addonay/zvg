//! Port of tiny-skia/path/src/dash.rs. This file is a mix of SkDashPath,
//! SkDashPathEffect, SkContourMeasure and SkPathMeasure.

const std = @import("std");
const Allocator = std.mem.Allocator;

const root = @import("root.zig");
const Point = root.Point;
const path_mod = @import("path.zig");
const Path = path_mod.Path;
const PathSegment = path_mod.PathSegment;
const PathSegmentsIter = path_mod.PathSegmentsIter;
const PathVerb = path_mod.PathVerb;
const PathBuilder = @import("path_builder.zig").PathBuilder;
const path_geometry = @import("path_geometry.zig");
const scalar = @import("scalar.zig");

/// A stroke dashing properties.
///
/// Contains an array of pairs, where the first number indicates an "on" interval
/// and the second one indicates an "off" interval;
/// a dash offset value and internal properties.
///
/// Guarantees (checked by `init`):
/// - The dash array always has an even number of values, at least two.
/// - All dash array values are finite and >= 0.
/// - The sum of all dash array values is positive and finite.
/// - Dash offset is finite.
pub const StrokeDash = struct {
    array: []const f32,
    offset: f32,
    interval_len: f32,
    first_len: f32, // TODO: PositiveF32 in Rust as well
    first_index: usize,

    /// Creates a new stroke dashing object. The array is copied into `arena`.
    /// Returns null when the array or the offset is not valid.
    pub fn init(arena: Allocator, dash_array: []const f32, dash_offset: f32) Allocator.Error!?StrokeDash {
        if (!std.math.isFinite(dash_offset)) return null;

        if (dash_array.len < 2 or dash_array.len % 2 != 0) return null;

        for (dash_array) |n| {
            if (n < 0.0) return null;
        }

        var sum: f32 = 0.0;
        for (dash_array) |n| {
            sum += n;
        }
        const interval_len = scalar.nonZeroPositive(sum) orelse return null;

        const offset = adjustDashOffset(dash_offset, interval_len);
        std.debug.assert(offset >= 0.0);
        std.debug.assert(offset < interval_len);

        const first = findFirstInterval(dash_array, offset);
        std.debug.assert(first.len >= 0.0);
        std.debug.assert(first.index < dash_array.len);

        return StrokeDash{
            .array = try arena.dupe(f32, dash_array),
            .offset = offset,
            .interval_len = interval_len,
            .first_len = first.len,
            .first_index = first.index,
        };
    }
};

// Adjust phase to be between 0 and len, "flipping" phase if negative.
// e.g., if len is 100, then phase of -20 (or -120) is equivalent to 80.
fn adjustDashOffset(offset_in: f32, len: f32) f32 {
    var offset = offset_in;
    if (offset < 0.0) {
        offset = -offset;
        if (offset > len) {
            offset = @rem(offset, len);
        }

        offset = len - offset;

        // Due to finite precision, it's possible that phase == len,
        // even after the subtract (if len >>> phase), so fix that here.
        std.debug.assert(offset <= len);
        if (offset == len) {
            offset = 0.0;
        }

        return offset;
    } else if (offset >= len) {
        return @rem(offset, len);
    } else {
        return offset;
    }
}

const FirstInterval = struct {
    len: f32,
    index: usize,
};

fn findFirstInterval(dash_array: []const f32, dash_offset_in: f32) FirstInterval {
    var dash_offset = dash_offset_in;
    for (dash_array, 0..) |gap, i| {
        if (dash_offset > gap or (dash_offset == gap and gap != 0.0)) {
            dash_offset -= gap;
        } else {
            return .{ .len = gap - dash_offset, .index = i };
        }
    }

    // If we get here, phase "appears" to be larger than our length. This
    // shouldn't happen with perfect precision, but we can accumulate errors
    // during the initial length computation (rounding can make our sum be too
    // big or too small. In that event, we just have to eat the error here.
    return .{ .len = dash_array[0], .index = 0 };
}

/// Converts `src` into a dashed path, allocating the result in `arena`.
///
/// `res_scale` can be obtained via `PathStroker.computeResolutionScale`.
///
/// Returns null when more than 1_000_000 dashes had to be produced
/// or when the final path has an invalid bounding box.
pub fn dashPath(arena: Allocator, src: *const Path, dash: StrokeDash, res_scale: f32) Allocator.Error!?Path {
    // We do not support the `cull_path` branch here.
    // Skia has a lot of code for cases when a path contains only a single zero-length line
    // or when a path is a rect. Not sure why.
    // We simply ignoring it for the sake of simplicity.

    // We also doesn't support the `SpecialLineRec` case.
    // I have no idea what the point in it.

    var pb: PathBuilder = .init;
    var dash_count: f32 = 0.0;
    var contours = ContourMeasureIter.init(src, res_scale);
    while (try contours.next(arena)) |contour| {
        var skip_first_segment = contour.is_closed;
        var added_segment = false;
        const length = contour.length;
        var index = dash.first_index;

        // Since the path length / dash length ratio may be arbitrarily large, we can exert
        // significant memory pressure while attempting to build the filtered path. To avoid this,
        // we simply give up dashing beyond a certain threshold.
        //
        // The original bug report (http://crbug.com/165432) is based on a path yielding more than
        // 90 million dash segments and crashing the memory allocator. A limit of 1 million
        // segments seems reasonable: at 2 verbs per segment * 9 bytes per verb, this caps the
        // maximum dash memory overhead at roughly 17MB per path.
        const max_dash_count: usize = 1000000;
        dash_count += length * @as(f32, @floatFromInt(dash.array.len >> 1)) / dash.interval_len;
        if (dash_count > @as(f32, @floatFromInt(max_dash_count))) {
            return null;
        }

        var distance: f32 = 0.0;
        var d_len: f32 = dash.first_len;

        while (distance < length) {
            std.debug.assert(d_len >= 0.0);
            added_segment = false;
            if (isEven(index) and !skip_first_segment) {
                added_segment = true;
                try contour.pushSegment(arena, distance, distance + d_len, true, &pb);
            }

            distance += d_len;

            // clear this so we only respect it the first time around
            skip_first_segment = false;

            // wrap around our intervals array if necessary
            index += 1;
            std.debug.assert(index <= dash.array.len);
            if (index == dash.array.len) {
                index = 0;
            }

            // fetch our next d_len
            d_len = dash.array[index];
        }

        // extend if we ended on a segment and we need to join up with the (skipped) initial segment
        if (contour.is_closed and isEven(dash.first_index) and dash.first_len >= 0.0) {
            try contour.pushSegment(arena, 0.0, dash.first_len, !added_segment, &pb);
        }
    }

    return pb.finish(arena);
}

fn isEven(x: usize) bool {
    return x % 2 == 0;
}

const max_t_value: u32 = 0x3FFFFFFF;

const ContourMeasureIter = struct {
    iter: PathSegmentsIter,
    tolerance: f32,

    fn init(path: *const Path, res_scale: f32) ContourMeasureIter {
        // can't use tangents, since we need [0..1..................2] to be seen
        // as definitely not a line (it is when drawn, but not parametrically)
        // so we compare midpoints
        const cheap_dist_limit: f32 = 0.5; // just made this value up

        return .{
            .iter = path.segments(),
            .tolerance = cheap_dist_limit * (1.0 / res_scale),
        };
    }

    // If it encounters a zero-length contour, it is skipped.
    fn next(self: *ContourMeasureIter, arena: Allocator) Allocator.Error!?ContourMeasure {
        // Note:
        // as we accumulate distance, we have to check that the result of +=
        // actually made it larger, since a very small delta might be > 0, but
        // still have no effect on distance (if distance >>> delta).
        //
        // We do this check below, and in compute_quad_segs and compute_cubic_segs

        var contour: ContourMeasure = .{};

        var point_index: usize = 0;
        var distance: f32 = 0.0;
        var have_seen_close = false;
        var prev_p: Point = .zero;
        while (self.iter.next()) |seg| {
            switch (seg) {
                .move_to => |p0| {
                    try contour.points.append(arena, p0);
                    prev_p = p0;
                },
                .line_to => |p0| {
                    const prev_d = distance;
                    distance = try contour.computeLineSeg(arena, prev_p, p0, distance, point_index);

                    if (distance > prev_d) {
                        try contour.points.append(arena, p0);
                        point_index += 1;
                    }

                    prev_p = p0;
                },
                .quad_to => |pts| {
                    const p0 = pts[0];
                    const p1 = pts[1];
                    const prev_d = distance;
                    distance = try contour.computeQuadSegs(
                        arena,
                        prev_p,
                        p0,
                        p1,
                        distance,
                        0,
                        max_t_value,
                        point_index,
                        self.tolerance,
                    );

                    if (distance > prev_d) {
                        try contour.points.append(arena, p0);
                        try contour.points.append(arena, p1);
                        point_index += 2;
                    }

                    prev_p = p1;
                },
                .cubic_to => |pts| {
                    const p0 = pts[0];
                    const p1 = pts[1];
                    const p2 = pts[2];
                    const prev_d = distance;
                    distance = try contour.computeCubicSegs(
                        arena,
                        prev_p,
                        p0,
                        p1,
                        p2,
                        distance,
                        0,
                        max_t_value,
                        point_index,
                        self.tolerance,
                    );

                    if (distance > prev_d) {
                        try contour.points.append(arena, p0);
                        try contour.points.append(arena, p1);
                        try contour.points.append(arena, p2);
                        point_index += 3;
                    }

                    prev_p = p2;
                },
                .close => {
                    have_seen_close = true;
                },
            }

            // TODO: to contour iter?
            if (self.iter.nextVerb() == @as(?PathVerb, .move)) {
                break;
            }
        }

        if (!std.math.isFinite(distance)) {
            return null;
        }

        if (have_seen_close) {
            const prev_d = distance;
            const first_pt = contour.points.items[0];
            distance = try contour.computeLineSeg(
                arena,
                contour.points.items[point_index],
                first_pt,
                distance,
                point_index,
            );

            if (distance > prev_d) {
                try contour.points.append(arena, first_pt);
            }
        }

        contour.length = distance;
        contour.is_closed = have_seen_close;

        if (contour.points.items.len == 0) {
            return null;
        }
        return contour;
    }
};

const SegmentType = enum {
    line,
    quad,
    cubic,
};

const Segment = struct {
    distance: f32, // total distance up to this point
    point_index: usize, // index into the ContourMeasure::points array
    t_value: u32,
    kind: SegmentType,

    fn scalarT(self: Segment) f32 {
        std.debug.assert(self.t_value <= max_t_value);
        // 1/kMaxTValue can't be represented as a float, but it's close and the limits work fine.
        const max_t_reciprocal: f32 = 1.0 / @as(f32, @floatFromInt(max_t_value));
        return @as(f32, @floatFromInt(self.t_value)) * max_t_reciprocal;
    }
};

const ContourMeasure = struct {
    segments: std.ArrayList(Segment) = .empty,
    points: std.ArrayList(Point) = .empty,
    length: f32 = 0.0,
    is_closed: bool = false,

    fn pushSegment(
        self: *const ContourMeasure,
        arena: Allocator,
        start_d_in: f32,
        stop_d_in: f32,
        start_with_move_to: bool,
        pb: *PathBuilder,
    ) Allocator.Error!void {
        var start_d = start_d_in;
        var stop_d = stop_d_in;

        if (start_d < 0.0) {
            start_d = 0.0;
        }

        if (stop_d > self.length) {
            stop_d = self.length;
        }

        if (!(start_d <= stop_d)) {
            // catch NaN values as well
            return;
        }

        const segments = self.segments.items;
        const points = self.points.items;
        if (segments.len == 0) {
            return;
        }

        const start_pos = self.distanceToSegment(start_d) orelse return;
        const seg_index = start_pos.index;
        var start_t = start_pos.t;
        var seg = segments[seg_index];

        const stop_pos = self.distanceToSegment(stop_d) orelse return;
        const stop_seg = segments[stop_pos.index];
        const stop_t = stop_pos.t;

        if (start_with_move_to) {
            var p: Point = .zero;
            computePosTan(points[seg.point_index..], seg.kind, start_t, &p, null);
            try pb.moveTo(arena, p.x, p.y);
        }

        if (seg.point_index == stop_seg.point_index) {
            try segmentTo(points[seg.point_index..], seg.kind, start_t, stop_t, arena, pb);
        } else {
            var new_seg_index = seg_index;
            while (true) {
                try segmentTo(points[seg.point_index..], seg.kind, start_t, 1.0, arena, pb);

                const old_point_index = seg.point_index;
                while (true) {
                    new_seg_index += 1;
                    if (segments[new_seg_index].point_index != old_point_index) {
                        break;
                    }
                }
                seg = segments[new_seg_index];

                start_t = 0.0;

                if (seg.point_index >= stop_seg.point_index) {
                    break;
                }
            }

            try segmentTo(points[seg.point_index..], seg.kind, 0.0, stop_t, arena, pb);
        }
    }

    fn distanceToSegment(self: *const ContourMeasure, distance: f32) ?SegmentPos {
        const segments = self.segments.items;
        std.debug.assert(distance >= 0.0 and distance <= self.length);

        var index: i32 = findSegment(segments, distance);
        // don't care if we hit an exact match or not, so we xor index if it is negative
        index ^= index >> 31;
        const idx: usize = @intCast(index);
        const seg = segments[idx];

        // now interpolate t-values with the prev segment (if possible)
        var start_t: f32 = 0.0;
        var start_d: f32 = 0.0;
        // check if the prev segment is legal, and references the same set of points
        if (idx > 0) {
            start_d = segments[idx - 1].distance;
            if (segments[idx - 1].point_index == seg.point_index) {
                std.debug.assert(segments[idx - 1].kind == seg.kind);
                start_t = segments[idx - 1].scalarT();
            }
        }

        std.debug.assert(seg.scalarT() > start_t);
        std.debug.assert(distance >= start_d);
        std.debug.assert(seg.distance > start_d);

        const t = start_t + (seg.scalarT() - start_t) * (distance - start_d) / (seg.distance - start_d);
        const nt = scalar.normalized(t) orelse return null;
        return .{ .index = idx, .t = nt };
    }

    fn computeLineSeg(
        self: *ContourMeasure,
        arena: Allocator,
        p0: Point,
        p1: Point,
        distance_in: f32,
        point_index: usize,
    ) Allocator.Error!f32 {
        const d = p0.distance(p1);
        std.debug.assert(d >= 0.0);
        var distance = distance_in;
        const prev_d = distance;
        distance += d;
        if (distance > prev_d) {
            std.debug.assert(point_index < self.points.items.len);
            try self.segments.append(arena, .{
                .distance = distance,
                .point_index = point_index,
                .t_value = max_t_value,
                .kind = .line,
            });
        }

        return distance;
    }

    fn computeQuadSegs(
        self: *ContourMeasure,
        arena: Allocator,
        p0: Point,
        p1: Point,
        p2: Point,
        distance_in: f32,
        min_t: u32,
        max_t: u32,
        point_index: usize,
        tolerance: f32,
    ) Allocator.Error!f32 {
        var distance = distance_in;
        if (tSpanBigEnough(max_t - min_t) != 0 and quadTooCurvy(p0, p1, p2, tolerance)) {
            var tmp: [5]Point = undefined;
            const half_t = (min_t + max_t) >> 1;

            path_geometry.chopQuadAt(&.{ p0, p1, p2 }, 0.5, &tmp);
            distance = try self.computeQuadSegs(
                arena,
                tmp[0],
                tmp[1],
                tmp[2],
                distance,
                min_t,
                half_t,
                point_index,
                tolerance,
            );
            distance = try self.computeQuadSegs(
                arena,
                tmp[2],
                tmp[3],
                tmp[4],
                distance,
                half_t,
                max_t,
                point_index,
                tolerance,
            );
        } else {
            const d = p0.distance(p2);
            const prev_d = distance;
            distance += d;
            if (distance > prev_d) {
                std.debug.assert(point_index < self.points.items.len);
                try self.segments.append(arena, .{
                    .distance = distance,
                    .point_index = point_index,
                    .t_value = max_t,
                    .kind = .quad,
                });
            }
        }

        return distance;
    }

    fn computeCubicSegs(
        self: *ContourMeasure,
        arena: Allocator,
        p0: Point,
        p1: Point,
        p2: Point,
        p3: Point,
        distance_in: f32,
        min_t: u32,
        max_t: u32,
        point_index: usize,
        tolerance: f32,
    ) Allocator.Error!f32 {
        var distance = distance_in;
        if (tSpanBigEnough(max_t - min_t) != 0 and cubicTooCurvy(p0, p1, p2, p3, tolerance)) {
            var tmp: [7]Point = undefined;
            const half_t = (min_t + max_t) >> 1;

            path_geometry.chopCubicAt2(&.{ p0, p1, p2, p3 }, 0.5, &tmp);
            distance = try self.computeCubicSegs(
                arena,
                tmp[0],
                tmp[1],
                tmp[2],
                tmp[3],
                distance,
                min_t,
                half_t,
                point_index,
                tolerance,
            );
            distance = try self.computeCubicSegs(
                arena,
                tmp[3],
                tmp[4],
                tmp[5],
                tmp[6],
                distance,
                half_t,
                max_t,
                point_index,
                tolerance,
            );
        } else {
            const d = p0.distance(p3);
            const prev_d = distance;
            distance += d;
            if (distance > prev_d) {
                std.debug.assert(point_index < self.points.items.len);
                try self.segments.append(arena, .{
                    .distance = distance,
                    .point_index = point_index,
                    .t_value = max_t,
                    .kind = .cubic,
                });
            }
        }

        return distance;
    }
};

const SegmentPos = struct {
    index: usize,
    t: f32,
};

fn findSegment(base: []const Segment, key: f32) i32 {
    var lo: u32 = 0;
    var hi: u32 = @intCast(base.len - 1);

    while (lo < hi) {
        const mid = (hi + lo) >> 1;
        if (base[mid].distance < key) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }

    if (base[hi].distance < key) {
        hi += 1;
        hi = ~hi;
    } else if (key < base[hi].distance) {
        hi = ~hi;
    }

    return @bitCast(hi);
}

fn computePosTan(
    points: []const Point,
    seg_kind: SegmentType,
    t: f32,
    pos: ?*Point,
    tangent: ?*Point,
) void {
    switch (seg_kind) {
        .line => {
            if (pos) |p| {
                p.* = Point.fromXy(
                    interp(points[0].x, points[1].x, t),
                    interp(points[0].y, points[1].y, t),
                );
            }

            if (tangent) |tan| {
                _ = tan.setNormalize(points[1].x - points[0].x, points[1].y - points[0].y);
            }
        },
        .quad => {
            const src = points[0..3];
            if (pos) |p| {
                p.* = path_geometry.evalQuadAt(src, t);
            }

            if (tangent) |tan| {
                tan.* = path_geometry.evalQuadTangentAt(src, t);
                _ = tan.normalize();
            }
        },
        .cubic => {
            const src = points[0..4];
            if (pos) |p| {
                p.* = path_geometry.evalCubicPosAt(src, t);
            }

            if (tangent) |tan| {
                tan.* = path_geometry.evalCubicTangentAt(src, t);
                _ = tan.normalize();
            }
        },
    }
}

fn segmentTo(
    points: []const Point,
    seg_kind: SegmentType,
    start_t: f32,
    stop_t: f32,
    arena: Allocator,
    pb: *PathBuilder,
) Allocator.Error!void {
    std.debug.assert(start_t <= stop_t);

    if (start_t == stop_t) {
        if (pb.lastPoint()) |pt| {
            // If the dash as a zero-length on segment, add a corresponding zero-length line.
            // The stroke code will add end caps to zero length lines as appropriate.
            try pb.lineTo(arena, pt.x, pt.y);
        }

        return;
    }

    switch (seg_kind) {
        .line => {
            if (stop_t == 1.0) {
                try pb.lineTo(arena, points[1].x, points[1].y);
            } else {
                try pb.lineTo(
                    arena,
                    interp(points[0].x, points[1].x, stop_t),
                    interp(points[0].y, points[1].y, stop_t),
                );
            }
        },
        .quad => {
            var tmp0: [5]Point = undefined;
            var tmp1: [5]Point = undefined;
            if (start_t == 0.0) {
                if (stop_t == 1.0) {
                    try pb.quadToPt(arena, points[1], points[2]);
                } else {
                    const stop_tt = boundExclusive(stop_t);
                    path_geometry.chopQuadAt(points, stop_tt, &tmp0);
                    try pb.quadToPt(arena, tmp0[1], tmp0[2]);
                }
            } else {
                const start_tt = boundExclusive(start_t);
                path_geometry.chopQuadAt(points, start_tt, &tmp0);
                if (stop_t == 1.0) {
                    try pb.quadToPt(arena, tmp0[3], tmp0[4]);
                } else {
                    const new_t = (stop_t - start_t) / (1.0 - start_t);
                    const new_t_excl = boundExclusive(new_t);
                    path_geometry.chopQuadAt(tmp0[2..], new_t_excl, &tmp1);
                    try pb.quadToPt(arena, tmp1[1], tmp1[2]);
                }
            }
        },
        .cubic => {
            var tmp0: [7]Point = undefined;
            var tmp1: [7]Point = undefined;
            if (start_t == 0.0) {
                if (stop_t == 1.0) {
                    try pb.cubicToPt(arena, points[1], points[2], points[3]);
                } else {
                    const stop_tt = boundExclusive(stop_t);
                    path_geometry.chopCubicAt2(points[0..4], stop_tt, &tmp0);
                    try pb.cubicToPt(arena, tmp0[1], tmp0[2], tmp0[3]);
                }
            } else {
                const start_tt = boundExclusive(start_t);
                path_geometry.chopCubicAt2(points[0..4], start_tt, &tmp0);
                if (stop_t == 1.0) {
                    try pb.cubicToPt(arena, tmp0[4], tmp0[5], tmp0[6]);
                } else {
                    const new_t = (stop_t - start_t) / (1.0 - start_t);
                    const new_t_excl = boundExclusive(new_t);
                    path_geometry.chopCubicAt2(tmp0[3..7], new_t_excl, &tmp1);
                    try pb.cubicToPt(arena, tmp1[1], tmp1[2], tmp1[3]);
                }
            }
        },
    }
}

/// `NormalizedF32Exclusive::new_bounded`: clamps into [EPSILON, 1 - EPSILON].
fn boundExclusive(n: f32) f32 {
    const eps = std.math.floatEps(f32);
    return @max(@min(n, 1.0 - eps), eps);
}

fn tSpanBigEnough(t_span: u32) u32 {
    std.debug.assert(t_span <= max_t_value);
    return t_span >> 10;
}

fn quadTooCurvy(p0: Point, p1: Point, p2: Point, tolerance: f32) bool {
    // diff = (a/4 + b/2 + c/4) - (a/2 + c/2)
    // diff = -a/4 + b/2 - c/4
    const dx = (p1.x * 0.5) - ((p0.x + p2.x) * 0.5 * 0.5);
    const dy = (p1.y * 0.5) - ((p0.y + p2.y) * 0.5 * 0.5);

    const dist = @max(@abs(dx), @abs(dy));
    return dist > tolerance;
}

fn cubicTooCurvy(p0: Point, p1: Point, p2: Point, p3: Point, tolerance: f32) bool {
    const n0 = cheapDistExceedsLimit(
        p1,
        interpSafe(p0.x, p3.x, 1.0 / 3.0),
        interpSafe(p0.y, p3.y, 1.0 / 3.0),
        tolerance,
    );

    const n1 = cheapDistExceedsLimit(
        p2,
        interpSafe(p0.x, p3.x, 2.0 / 3.0),
        interpSafe(p0.y, p3.y, 2.0 / 3.0),
        tolerance,
    );

    return n0 or n1;
}

fn cheapDistExceedsLimit(pt: Point, x: f32, y: f32, tolerance: f32) bool {
    const dist = @max(@abs(x - pt.x), @abs(y - pt.y));
    // just made up the 1/2
    return dist > tolerance;
}

/// Linearly interpolate between A and B, based on t.
///
/// If t is 0, return A. If t is 1, return B else interpolate.
fn interp(a: f32, b: f32, t: f32) f32 {
    return a + (b - a) * t;
}

fn interpSafe(a: f32, b: f32, t: f32) f32 {
    std.debug.assert(t >= 0.0 and t <= 1.0);
    return a + (b - a) * t;
}

test "stroke dash validation" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expect((try StrokeDash.init(arena, &.{}, 0.0)) == null);
    try std.testing.expect((try StrokeDash.init(arena, &.{1.0}, 0.0)) == null);
    try std.testing.expect((try StrokeDash.init(arena, &.{ 1.0, 2.0, 3.0 }, 0.0)) == null);
    try std.testing.expect((try StrokeDash.init(arena, &.{ 1.0, -2.0 }, 0.0)) == null);
    try std.testing.expect((try StrokeDash.init(arena, &.{ 0.0, 0.0 }, 0.0)) == null);
    try std.testing.expect((try StrokeDash.init(arena, &.{ 1.0, -1.0 }, 0.0)) == null);
    try std.testing.expect((try StrokeDash.init(arena, &.{ 1.0, 1.0 }, std.math.inf(f32))) == null);
    try std.testing.expect((try StrokeDash.init(arena, &.{ 1.0, std.math.inf(f32) }, 0.0)) == null);
}

test "stroke dash bug 26" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(arena, 665.54, 287.3);
    try pb.lineTo(arena, 675.67, 273.04);
    try pb.lineTo(arena, 675.52, 271.32);
    try pb.lineTo(arena, 674.79, 269.61);
    try pb.lineTo(arena, 674.05, 268.04);
    try pb.lineTo(arena, 672.88, 266.47);
    try pb.lineTo(arena, 671.27, 264.9);
    const path = (try pb.finish(arena)).?;

    const stroke_dash = (try StrokeDash.init(arena, &.{ 6.0, 4.5 }, 0.0)).?;

    try std.testing.expect((try dashPath(arena, &path, stroke_dash, 1.0)) != null);
}
