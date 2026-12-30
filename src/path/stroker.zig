//! Port of tiny-skia/path/src/stroker.rs. Based on SkStroke.cpp (Android Open
//! Source Project, Google Inc., Yevhenii Reizner). The Rust builder swaps and
//! the function pointers stay as they are: `SwappableBuilders` holds two
//! pointers, and `swap` swaps only those pointers.

const std = @import("std");
const Allocator = std.mem.Allocator;

const root = @import("root.zig");
const Point = root.Point;
const path_mod = @import("path.zig");
const Path = path_mod.Path;
const PathSegment = path_mod.PathSegment;
const PathSegmentsIter = path_mod.PathSegmentsIter;
const PathBuilder = @import("path_builder.zig").PathBuilder;
const PathDirection = @import("path_builder.zig").PathDirection;
const path_geometry = @import("path_geometry.zig");
const scalar = @import("scalar.zig");
const transform_mod = @import("transform.zig");
const Transform = transform_mod.Transform;
const dash = @import("dash.zig");
const StrokeDash = dash.StrokeDash;

const scalar_nearly_zero: f32 = 1.0 / 4096.0; // SCALAR_NEARLY_ZERO
const scalar_root_2_over_2: f32 = 0.707106781; // SCALAR_ROOT_2_OVER_2

/// Stroke properties.
pub const Stroke = struct {
    /// A stroke thickness.
    ///
    /// Must be >= 0.
    ///
    /// When set to 0, a hairline stroking will be used.
    ///
    /// Default: 1.0
    width: f32 = 1.0,

    /// The limit at which a sharp corner is drawn beveled.
    ///
    /// Default: 4.0
    miter_limit: f32 = 4.0,

    /// A stroke line cap.
    ///
    /// Default: Butt
    line_cap: LineCap = LineCap.default,

    /// A stroke line join.
    ///
    /// Default: Miter
    line_join: LineJoin = LineJoin.default,

    /// A stroke dashing properties.
    ///
    /// Default: None
    dash: ?StrokeDash = null,

    pub const default: Stroke = .{};
};

/// Draws at the beginning and end of an open path contour.
pub const LineCap = enum {
    /// No stroke extension.
    butt,
    /// Adds circle.
    round,
    /// Adds square.
    square,

    pub const default: LineCap = .butt;
};

/// Specifies how corners are drawn when a shape is stroked.
///
/// Join affects the four corners of a stroked rectangle, and the connected segments in a
/// stroked path.
///
/// Choose miter join to draw sharp corners. Choose round join to draw a circle with a
/// radius equal to the stroke width on top of the corner. Choose bevel join to minimally
/// connect the thick strokes.
///
/// The fill path constructed to describe the stroked path respects the join setting but may
/// not contain the actual join. For instance, a fill path constructed with round joins does
/// not necessarily include circles at each connected segment.
pub const LineJoin = enum {
    /// Extends to miter limit, then switches to bevel.
    miter,
    /// Extends to miter limit, then clips the corner.
    miter_clip,
    /// Adds circle.
    round,
    /// Connects outside edges.
    bevel,

    pub const default: LineJoin = .miter;
};

const quad_recursive_limit: usize = 3;

// quads with extreme widths (e.g. (0,1) (1,6) (0,3) width=5e7) recurse to point of failure
// largest seen for normal cubics: 5, 26
// largest seen for normal quads: 11
const recursive_limits: [4]i32 = .{ 5 * 3, 26 * 3, 11 * 3, 11 * 3 }; // 3x limits seen in practice

const CapProc = *const fn (
    arena: Allocator,
    pivot: Point,
    normal: Point,
    stop: Point,
    other_path: ?*const PathBuilder,
    path: *PathBuilder,
) Allocator.Error!void;

const JoinProc = *const fn (
    arena: Allocator,
    before_unit_normal: Point,
    pivot: Point,
    after_unit_normal: Point,
    radius: f32,
    inv_miter_limit: f32,
    prev_is_line: bool,
    curr_is_line: bool,
    builders: *SwappableBuilders,
) Allocator.Error!void;

const ReductionType = enum {
    point, // all curve points are practically identical
    line, // the control point is on the line between the ends
    quad, // the control point is outside the line between the ends
    degenerate, // the control point is on the line but outside the ends
    degenerate2, // two control points are on the line but outside ends (cubic)
    degenerate3, // three areas of max curvature found (for cubic)
};

const StrokeType = enum(i32) {
    outer = 1, // use sign-opposite values later to flip perpendicular axis
    inner = -1,
};

const ResultType = enum {
    split, // the caller should split the quad stroke in two
    degenerate, // the caller should add a line
    quad, // the caller should (continue to try to) add a quad stroke
};

const IntersectRayType = enum {
    ctrl_pt,
    result_type,
};

/// Two builders that joins can swap: Skia swaps the pointers to the inner and
/// outer builders during joining, not the builders themselves.
const SwappableBuilders = struct {
    inner: *PathBuilder,
    outer: *PathBuilder,

    fn swap(self: *SwappableBuilders) void {
        const tmp = self.inner;
        self.inner = self.outer;
        self.outer = tmp;
    }
};

/// Stroke a path. `Path.stroke` in Rust is `PathStroker::new().stroke(..)`.
pub fn strokePath(arena: Allocator, path: *const Path, opts: Stroke, resolution_scale: f32) Allocator.Error!?Path {
    var stroker: PathStroker = .init;
    return stroker.stroke(arena, path, opts, resolution_scale);
}

/// A path stroker.
pub const PathStroker = struct {
    radius: f32 = 0.0,
    inv_miter_limit: f32 = 0.0,
    res_scale: f32 = 1.0,
    inv_res_scale: f32 = 1.0,
    inv_res_scale_squared: f32 = 1.0,

    first_normal: Point = .zero,
    prev_normal: Point = .zero,
    first_unit_normal: Point = .zero,
    prev_unit_normal: Point = .zero,

    // on original path
    first_pt: Point = .zero,
    prev_pt: Point = .zero,

    first_outer_pt: Point = .zero,
    first_outer_pt_index_in_contour: usize = 0,
    segment_count: i32 = -1,
    prev_is_line: bool = false,

    capper: CapProc = buttCapper,
    joiner: JoinProc = miterJoiner,

    // outer is our working answer, inner is temp
    inner: PathBuilder = .default,
    outer: PathBuilder = .default,
    cusper: PathBuilder = .default,

    stroke_type: StrokeType = .outer,

    recursion_depth: i32 = 0, // track stack depth to abort if numerics run amok
    found_tangents: bool = false, // do less work until tangents meet (cubic)
    join_completed: bool = false, // previous join was not degenerate

    /// Creates a new PathStroker.
    pub const init: PathStroker = .{};

    /// Computes a resolution scale.
    ///
    /// Resolution scale is the "intended" resolution for the output. Default is 1.0.
    ///
    /// Larger values (res > 1) indicate that the result should be more precise, since it will
    /// be zoomed up, and small errors will be magnified.
    ///
    /// Smaller values (0 < res < 1) indicate that the result can be less precise, since it will
    /// be zoomed down, and small errors may be invisible.
    pub fn computeResolutionScale(ts: Transform) f32 {
        const sx = Point.fromXy(ts.sx, ts.kx).length();
        const sy = Point.fromXy(ts.ky, ts.sy).length();
        if (std.math.isFinite(sx) and std.math.isFinite(sy)) {
            const scale = @max(sx, sy);
            if (scale > 0.0) {
                return scale;
            }
        }

        return 1.0;
    }

    /// Strokes the path.
    ///
    /// Can be called multiple times to reuse allocated buffers.
    ///
    /// `resolution_scale` can be obtained via `computeResolutionScale`.
    pub fn stroke(self: *PathStroker, arena: Allocator, path: *const Path, opts: Stroke, resolution_scale: f32) Allocator.Error!?Path {
        const width = scalar.nonZeroPositive(opts.width) orelse return null;
        return self.strokeInner(
            arena,
            path,
            width,
            opts.miter_limit,
            opts.line_cap,
            opts.line_join,
            resolution_scale,
        );
    }

    fn strokeInner(
        self: *PathStroker,
        arena: Allocator,
        path: *const Path,
        width: f32,
        miter_limit: f32,
        line_cap: LineCap,
        line_join_in: LineJoin,
        res_scale: f32,
    ) Allocator.Error!?Path {
        // TODO: stroke_rect optimization

        var line_join = line_join_in;
        var inv_miter_limit: f32 = 0.0;

        if (line_join == .miter) {
            if (miter_limit <= 1.0) {
                line_join = .bevel;
            } else {
                inv_miter_limit = 1.0 / miter_limit;
            }
        }

        if (line_join == .miter_clip) {
            inv_miter_limit = 1.0 / miter_limit;
        }

        self.res_scale = res_scale;
        // The '4' below matches the fill scan converter's error term.
        self.inv_res_scale = 1.0 / (res_scale * 4.0);
        self.inv_res_scale_squared = self.inv_res_scale * self.inv_res_scale;

        self.radius = width * 0.5;
        self.inv_miter_limit = inv_miter_limit;

        self.first_normal = .zero;
        self.prev_normal = .zero;
        self.first_unit_normal = .zero;
        self.prev_unit_normal = .zero;

        self.first_pt = .zero;
        self.prev_pt = .zero;

        self.first_outer_pt = .zero;
        self.first_outer_pt_index_in_contour = 0;
        self.segment_count = -1;
        self.prev_is_line = false;

        self.capper = capFactory(line_cap);
        self.joiner = joinFactory(line_join);

        // Need some estimate of how large our final result (fOuter)
        // and our per-contour temp (fInner) will be, so we don't spend
        // extra time repeatedly growing these arrays.
        //
        // 1x for inner == 'wag' (worst contour length would be better guess)
        self.inner.clear();
        try self.inner.reserve(arena, path.verbs.len, path.points.len);

        // 3x for result == inner + outer + join (swag)
        self.outer.clear();
        try self.outer.reserve(arena, path.verbs.len * 3, path.points.len * 3);

        self.cusper.clear();

        self.stroke_type = .outer;

        self.recursion_depth = 0;
        self.found_tangents = false;
        self.join_completed = false;

        var last_segment_is_line = false;
        var iter = path.segments();
        iter.setAutoClose(true);
        while (iter.next()) |segment| {
            switch (segment) {
                .move_to => |p| {
                    try self.moveTo(arena, p);
                },
                .line_to => |p| {
                    try self.lineTo(arena, p, &iter);
                    last_segment_is_line = true;
                },
                .quad_to => |pts| {
                    try self.quadTo(arena, pts[0], pts[1]);
                    last_segment_is_line = false;
                },
                .cubic_to => |pts| {
                    try self.cubicTo(arena, pts[0], pts[1], pts[2]);
                    last_segment_is_line = false;
                },
                .close => {
                    if (line_cap != .butt) {
                        // If the stroke consists of a moveTo followed by a close, treat it
                        // as if it were followed by a zero-length line. Lines without length
                        // can have square and round end caps.
                        if (self.hasOnlyMoveTo()) {
                            try self.lineTo(arena, self.moveToPt(), null);
                            last_segment_is_line = true;
                            continue;
                        }

                        // If the stroke consists of a moveTo followed by one or more zero-length
                        // verbs, then followed by a close, treat is as if it were followed by a
                        // zero-length line. Lines without length can have square & round end caps.
                        if (self.isCurrentContourEmpty()) {
                            last_segment_is_line = true;
                            continue;
                        }
                    }

                    try self.close(arena, last_segment_is_line);
                },
            }
        }

        return self.finish(arena, last_segment_is_line);
    }

    fn builders(self: *PathStroker) SwappableBuilders {
        return .{
            .inner = &self.inner,
            .outer = &self.outer,
        };
    }

    fn moveToPt(self: *const PathStroker) Point {
        return self.first_pt;
    }

    fn moveTo(self: *PathStroker, arena: Allocator, p: Point) Allocator.Error!void {
        if (self.segment_count > 0) {
            try self.finishContour(arena, false, false);
        }

        self.segment_count = 0;
        self.first_pt = p;
        self.prev_pt = p;
        self.join_completed = false;
    }

    fn lineTo(self: *PathStroker, arena: Allocator, p: Point, iter: ?*const PathSegmentsIter) Allocator.Error!void {
        const teeny_line = self.prev_pt.equalsWithinTolerance(p, scalar_nearly_zero * self.inv_res_scale);
        if (isButtCapper(self.capper) and teeny_line) {
            return;
        }

        const has_tangent = if (iter) |i| i.hasValidTangent() else false;
        if (teeny_line and (self.join_completed or has_tangent)) {
            return;
        }

        var normal: Point = .zero;
        var unit_normal: Point = .zero;
        const joined = try self.preJoinTo(arena, p, true, &normal, &unit_normal);
        if (!joined) {
            return;
        }

        try self.outer.lineTo(arena, p.x + normal.x, p.y + normal.y);
        try self.inner.lineTo(arena, p.x - normal.x, p.y - normal.y);

        self.postJoinTo(p, normal, unit_normal);
    }

    fn quadTo(self: *PathStroker, arena: Allocator, p1: Point, p2: Point) Allocator.Error!void {
        const quad = [3]Point{ self.prev_pt, p1, p2 };
        const reduced = checkQuadLinear(&quad);
        const reduction = reduced.point;
        const reduction_type = reduced.kind;
        if (reduction_type == .point) {
            // If the stroke consists of a moveTo followed by a degenerate curve, treat it
            // as if it were followed by a zero-length line. Lines without length
            // can have square and round end caps.
            try self.lineTo(arena, p2, null);
            return;
        }

        if (reduction_type == .line) {
            try self.lineTo(arena, p2, null);
            return;
        }

        if (reduction_type == .degenerate) {
            try self.lineTo(arena, reduction, null);
            const save_joiner = self.joiner;
            self.joiner = roundJoiner;
            try self.lineTo(arena, p2, null);
            self.joiner = save_joiner;
            return;
        }

        std.debug.assert(reduction_type == .quad);

        var normal_ab: Point = .zero;
        var unit_ab: Point = .zero;
        var normal_bc: Point = .zero;
        var unit_bc: Point = .zero;
        const joined = try self.preJoinTo(arena, p1, false, &normal_ab, &unit_ab);
        if (!joined) {
            try self.lineTo(arena, p2, null);
            return;
        }

        var quad_points: QuadConstruct = .{};
        self.initQuad(.outer, 0.0, 1.0, &quad_points);
        _ = try self.quadStroke(arena, &quad, &quad_points);
        self.initQuad(.inner, 0.0, 1.0, &quad_points);
        _ = try self.quadStroke(arena, &quad, &quad_points);

        const ok = setNormalUnitNormal(
            quad[1],
            quad[2],
            self.res_scale,
            self.radius,
            &normal_bc,
            &unit_bc,
        );
        if (!ok) {
            normal_bc = normal_ab;
            unit_bc = unit_ab;
        }

        self.postJoinTo(p2, normal_bc, unit_bc);
    }

    fn cubicTo(self: *PathStroker, arena: Allocator, pt1: Point, pt2: Point, pt3: Point) Allocator.Error!void {
        const cubic = [4]Point{ self.prev_pt, pt1, pt2, pt3 };
        var reduction: [3]Point = .{ .zero, .zero, .zero };
        var tangent_pt: Point = .zero;
        const reduction_type = checkCubicLinear(&cubic, &reduction, &tangent_pt);
        if (reduction_type == .point) {
            // If the stroke consists of a moveTo followed by a degenerate curve, treat it
            // as if it were followed by a zero-length line. Lines without length
            // can have square and round end caps.
            try self.lineTo(arena, pt3, null);
            return;
        }

        if (reduction_type == .line) {
            try self.lineTo(arena, pt3, null);
            return;
        }

        if (@backingInt(ReductionType.degenerate) <= @backingInt(reduction_type) and
            @backingInt(ReductionType.degenerate3) >= @backingInt(reduction_type))
        {
            try self.lineTo(arena, reduction[0], null);
            const save_joiner = self.joiner;
            self.joiner = roundJoiner;
            if (@backingInt(ReductionType.degenerate2) <= @backingInt(reduction_type)) {
                try self.lineTo(arena, reduction[1], null);
            }

            if (reduction_type == .degenerate3) {
                try self.lineTo(arena, reduction[2], null);
            }

            try self.lineTo(arena, pt3, null);
            self.joiner = save_joiner;
            return;
        }

        std.debug.assert(reduction_type == .quad);
        var normal_ab: Point = .zero;
        var unit_ab: Point = .zero;
        var normal_cd: Point = .zero;
        var unit_cd: Point = .zero;
        const joined = try self.preJoinTo(arena, tangent_pt, false, &normal_ab, &unit_ab);
        if (!joined) {
            try self.lineTo(arena, pt3, null);
            return;
        }

        var t_values_buf: [3]f32 = .{ 0.0, 0.0, 0.0 };
        const t_values = path_geometry.findCubicInflections(&cubic, &t_values_buf);
        var last_t: f32 = 0.0;
        var index: usize = 0;
        while (index <= t_values.len) : (index += 1) {
            const next_t: f32 = if (index < t_values.len) t_values[index] else 1.0;

            var quad_points: QuadConstruct = .{};
            self.initQuad(.outer, last_t, next_t, &quad_points);
            _ = try self.cubicStroke(arena, &cubic, &quad_points);
            self.initQuad(.inner, last_t, next_t, &quad_points);
            _ = try self.cubicStroke(arena, &cubic, &quad_points);
            last_t = next_t;
        }

        if (path_geometry.findCubicCusp(&cubic)) |cusp| {
            const cusp_loc = path_geometry.evalCubicPosAt(&cubic, cusp);
            try self.cusper.pushCircle(arena, cusp_loc.x, cusp_loc.y, self.radius);
        }

        // emit the join even if one stroke succeeded but the last one failed
        // this avoids reversing an inner stroke with a partial path followed by another moveto
        self.setCubicEndNormal(&cubic, normal_ab, unit_ab, &normal_cd, &unit_cd);

        self.postJoinTo(pt3, normal_cd, unit_cd);
    }

    fn cubicStroke(self: *PathStroker, arena: Allocator, cubic: *const [4]Point, quad_points: *QuadConstruct) Allocator.Error!bool {
        if (!self.found_tangents) {
            const result_type = self.tangentsMeet(cubic, quad_points);
            if (result_type != .quad) {
                const ok = pointsWithinDist(
                    quad_points.quad[0],
                    quad_points.quad[2],
                    self.inv_res_scale,
                );
                if ((result_type == .degenerate or ok) and self.cubicMidOnLine(cubic, quad_points)) {
                    try self.addDegenerateLine(arena, quad_points);
                    return true;
                }
            } else {
                self.found_tangents = true;
            }
        }

        if (self.found_tangents) {
            const result_type = self.compareQuadCubic(cubic, quad_points);
            if (result_type == .quad) {
                const stroke_pts = quad_points.quad;
                if (self.stroke_type == .outer) {
                    try self.outer.quadTo(arena, stroke_pts[1].x, stroke_pts[1].y, stroke_pts[2].x, stroke_pts[2].y);
                } else {
                    try self.inner.quadTo(arena, stroke_pts[1].x, stroke_pts[1].y, stroke_pts[2].x, stroke_pts[2].y);
                }

                return true;
            }

            if (result_type == .degenerate) {
                if (!quad_points.opposite_tangents) {
                    try self.addDegenerateLine(arena, quad_points);
                    return true;
                }
            }
        }

        // Rust checks `quad[2].x` twice here; kept as is.
        if (!std.math.isFinite(quad_points.quad[2].x) or !std.math.isFinite(quad_points.quad[2].x)) {
            return false; // just abort if projected quad isn't representable
        }

        self.recursion_depth += 1;
        if (self.recursion_depth > recursive_limits[@intFromBool(self.found_tangents)]) {
            return false; // just abort if projected quad isn't representable
        }

        var half: QuadConstruct = .{};
        if (!half.initWithStart(quad_points)) {
            try self.addDegenerateLine(arena, quad_points);
            self.recursion_depth -= 1;
            return true;
        }

        const first_ok = try self.cubicStroke(arena, cubic, &half);
        if (!first_ok) {
            return false;
        }

        if (!half.initWithEnd(quad_points)) {
            try self.addDegenerateLine(arena, quad_points);
            self.recursion_depth -= 1;
            return true;
        }

        const second_ok = try self.cubicStroke(arena, cubic, &half);
        if (!second_ok) {
            return false;
        }

        self.recursion_depth -= 1;
        return true;
    }

    fn cubicMidOnLine(self: *const PathStroker, cubic: *const [4]Point, quad_points: *QuadConstruct) bool {
        var stroke_mid: Point = .zero;
        self.cubicQuadMid(cubic, quad_points, &stroke_mid);
        const dist = ptToLine(stroke_mid, quad_points.quad[0], quad_points.quad[2]);
        return dist < self.inv_res_scale_squared;
    }

    fn cubicQuadMid(self: *const PathStroker, cubic: *const [4]Point, quad_points: *QuadConstruct, mid: *Point) void {
        var cubic_mid_pt: Point = .zero;
        self.cubicPerpRay(cubic, quad_points.mid_t, &cubic_mid_pt, mid, null);
    }

    // Given a cubic and t, return the point on curve,
    // its perpendicular, and the perpendicular tangent.
    fn cubicPerpRay(
        self: *const PathStroker,
        cubic: *const [4]Point,
        t: f32,
        t_pt: *Point,
        on_pt: *Point,
        tangent: ?*Point,
    ) void {
        t_pt.* = path_geometry.evalCubicPosAt(cubic, t);
        var dxy = path_geometry.evalCubicTangentAt(cubic, t);

        var chopped: [7]Point = undefined;
        if (isZeroPt(dxy)) {
            var c_points: []const Point = cubic;
            if (isNearlyZero(t)) {
                dxy = sub(cubic[2], cubic[0]);
            } else if (isNearlyZero(1.0 - t)) {
                dxy = sub(cubic[3], cubic[1]);
            } else {
                // If the cubic inflection falls on the cusp, subdivide the cubic
                // to find the tangent at that point.
                //
                // `t` is strictly inside (0, 1) here, because the two checks above
                // rule out the ends.
                path_geometry.chopCubicAt2(cubic, t, &chopped);
                dxy = sub(chopped[3], chopped[2]);
                if (isZeroPt(dxy)) {
                    dxy = sub(chopped[3], chopped[1]);
                    c_points = &chopped;
                }
            }

            if (isZeroPt(dxy)) {
                dxy = sub(c_points[3], c_points[0]);
            }
        }

        self.setRayPoints(t_pt.*, &dxy, on_pt, tangent);
    }

    fn setCubicEndNormal(
        self: *PathStroker,
        cubic: *const [4]Point,
        normal_ab: Point,
        unit_normal_ab: Point,
        normal_cd: *Point,
        unit_normal_cd: *Point,
    ) void {
        var ab = sub(cubic[1], cubic[0]);
        var cd = sub(cubic[3], cubic[2]);

        var degenerate_ab = degenerateVector(ab);
        var degenerate_cb = degenerateVector(cd);

        if (degenerate_ab and degenerate_cb) {
            normal_cd.* = normal_ab;
            unit_normal_cd.* = unit_normal_ab;
            return;
        }

        if (degenerate_ab) {
            ab = sub(cubic[2], cubic[0]);
            degenerate_ab = degenerateVector(ab);
        }

        if (degenerate_cb) {
            cd = sub(cubic[3], cubic[1]);
            degenerate_cb = degenerateVector(cd);
        }

        if (degenerate_ab or degenerate_cb) {
            normal_cd.* = normal_ab;
            unit_normal_cd.* = unit_normal_ab;
            return;
        }

        const res = setNormalUnitNormal2(cd, self.radius, normal_cd, unit_normal_cd);
        std.debug.assert(res);
    }

    fn compareQuadCubic(self: *PathStroker, cubic: *const [4]Point, quad_points: *QuadConstruct) ResultType {
        // get the quadratic approximation of the stroke
        self.cubicQuadEnds(cubic, quad_points);
        const result_type = self.intersectRay(.ctrl_pt, quad_points);
        if (result_type != .quad) {
            return result_type;
        }

        // project a ray from the curve to the stroke
        // points near midpoint on quad, midpoint on cubic
        var ray0: Point = .zero;
        var ray1: Point = .zero;
        self.cubicPerpRay(cubic, quad_points.mid_t, &ray1, &ray0, null);
        const stroke_copy = quad_points.quad;
        const ray = [2]Point{ ray0, ray1 };
        return self.strokeCloseEnough(&stroke_copy, &ray, quad_points);
    }

    // Given a cubic and a t range, find the start and end if they haven't been found already.
    fn cubicQuadEnds(self: *PathStroker, cubic: *const [4]Point, quad_points: *QuadConstruct) void {
        if (!quad_points.start_set) {
            var cubic_start_pt: Point = .zero;
            self.cubicPerpRay(
                cubic,
                quad_points.start_t,
                &cubic_start_pt,
                &quad_points.quad[0],
                &quad_points.tangent_start,
            );
            quad_points.start_set = true;
        }

        if (!quad_points.end_set) {
            var cubic_end_pt: Point = .zero;
            self.cubicPerpRay(
                cubic,
                quad_points.end_t,
                &cubic_end_pt,
                &quad_points.quad[2],
                &quad_points.tangent_end,
            );
            quad_points.end_set = true;
        }
    }

    fn close(self: *PathStroker, arena: Allocator, is_line: bool) Allocator.Error!void {
        try self.finishContour(arena, true, is_line);
    }

    fn finishContour(self: *PathStroker, arena: Allocator, close_contour: bool, curr_is_line: bool) Allocator.Error!void {
        if (self.segment_count > 0) {
            if (close_contour) {
                var b = self.builders();
                try self.joiner(
                    arena,
                    self.prev_unit_normal,
                    self.prev_pt,
                    self.first_unit_normal,
                    self.radius,
                    self.inv_miter_limit,
                    self.prev_is_line,
                    curr_is_line,
                    &b,
                );
                try self.outer.close(arena);

                // now add inner as its own contour
                const pt = self.inner.lastPoint() orelse Point.zero;
                try self.outer.moveTo(arena, pt.x, pt.y);
                try self.outer.reversePathTo(arena, &self.inner);
                try self.outer.close(arena);
            } else {
                // add caps to start and end

                // cap the end
                const pt = self.inner.lastPoint() orelse Point.zero;
                const other_path: ?*const PathBuilder = if (curr_is_line) &self.inner else null;
                try self.capper(
                    arena,
                    self.prev_pt,
                    self.prev_normal,
                    pt,
                    other_path,
                    &self.outer,
                );
                try self.outer.reversePathTo(arena, &self.inner);

                // cap the start
                const other_path_start: ?*const PathBuilder = if (self.prev_is_line) &self.inner else null;
                try self.capper(
                    arena,
                    self.first_pt,
                    neg(self.first_normal),
                    self.first_outer_pt,
                    other_path_start,
                    &self.outer,
                );
                try self.outer.close(arena);
            }

            if (!self.cusper.isEmpty()) {
                try self.outer.pushPathBuilder(arena, &self.cusper);
                self.cusper.clear();
            }
        }

        // since we may re-use `inner`, we rewind instead of reset, to save on
        // reallocating its internal storage.
        self.inner.clear();
        self.segment_count = -1;
        self.first_outer_pt_index_in_contour = self.outer.points.items.len;
    }

    fn preJoinTo(
        self: *PathStroker,
        arena: Allocator,
        p: Point,
        curr_is_line: bool,
        normal: *Point,
        unit_normal: *Point,
    ) Allocator.Error!bool {
        std.debug.assert(self.segment_count >= 0);

        const prev_x = self.prev_pt.x;
        const prev_y = self.prev_pt.y;

        const normal_set = setNormalUnitNormal(
            self.prev_pt,
            p,
            self.res_scale,
            self.radius,
            normal,
            unit_normal,
        );
        if (!normal_set) {
            if (isButtCapper(self.capper)) {
                return false;
            }

            // Square caps and round caps draw even if the segment length is zero.
            // Since the zero length segment has no direction, set the orientation
            // to upright as the default orientation.
            normal.* = Point.fromXy(self.radius, 0.0);
            unit_normal.* = Point.fromXy(1.0, 0.0);
        }

        if (self.segment_count == 0) {
            self.first_normal = normal.*;
            self.first_unit_normal = unit_normal.*;
            self.first_outer_pt = Point.fromXy(prev_x + normal.x, prev_y + normal.y);

            try self.outer.moveTo(arena, self.first_outer_pt.x, self.first_outer_pt.y);
            try self.inner.moveTo(arena, prev_x - normal.x, prev_y - normal.y);
        } else {
            // we have a previous segment
            var b = self.builders();
            try self.joiner(
                arena,
                self.prev_unit_normal,
                self.prev_pt,
                unit_normal.*,
                self.radius,
                self.inv_miter_limit,
                self.prev_is_line,
                curr_is_line,
                &b,
            );
        }
        self.prev_is_line = curr_is_line;
        return true;
    }

    fn postJoinTo(self: *PathStroker, p: Point, normal: Point, unit_normal: Point) void {
        self.join_completed = true;
        self.prev_pt = p;
        self.prev_unit_normal = unit_normal;
        self.prev_normal = normal;
        self.segment_count += 1;
    }

    fn initQuad(self: *PathStroker, stroke_type: StrokeType, start: f32, end: f32, quad_points: *QuadConstruct) void {
        self.stroke_type = stroke_type;
        self.found_tangents = false;
        _ = quad_points.init(start, end);
    }

    fn quadStroke(self: *PathStroker, arena: Allocator, quad: *const [3]Point, quad_points: *QuadConstruct) Allocator.Error!bool {
        const result_type = self.compareQuadQuad(quad, quad_points);
        if (result_type == .quad) {
            const path: *PathBuilder = if (self.stroke_type == .outer) &self.outer else &self.inner;

            try path.quadTo(
                arena,
                quad_points.quad[1].x,
                quad_points.quad[1].y,
                quad_points.quad[2].x,
                quad_points.quad[2].y,
            );

            return true;
        }

        if (result_type == .degenerate) {
            try self.addDegenerateLine(arena, quad_points);
            return true;
        }

        self.recursion_depth += 1;
        if (self.recursion_depth > recursive_limits[quad_recursive_limit]) {
            return false; // just abort if projected quad isn't representable
        }

        var half: QuadConstruct = .{};
        _ = half.initWithStart(quad_points);
        const first_ok = try self.quadStroke(arena, quad, &half);
        if (!first_ok) {
            return false;
        }

        _ = half.initWithEnd(quad_points);
        const second_ok = try self.quadStroke(arena, quad, &half);
        if (!second_ok) {
            return false;
        }

        self.recursion_depth -= 1;
        return true;
    }

    fn compareQuadQuad(self: *PathStroker, quad: *const [3]Point, quad_points: *QuadConstruct) ResultType {
        // get the quadratic approximation of the stroke
        if (!quad_points.start_set) {
            var quad_start_pt: Point = .zero;
            self.quadPerpRay(
                quad,
                quad_points.start_t,
                &quad_start_pt,
                &quad_points.quad[0],
                &quad_points.tangent_start,
            );
            quad_points.start_set = true;
        }

        if (!quad_points.end_set) {
            var quad_end_pt: Point = .zero;
            self.quadPerpRay(
                quad,
                quad_points.end_t,
                &quad_end_pt,
                &quad_points.quad[2],
                &quad_points.tangent_end,
            );
            quad_points.end_set = true;
        }

        const result_type = self.intersectRay(.ctrl_pt, quad_points);
        if (result_type != .quad) {
            return result_type;
        }

        // project a ray from the curve to the stroke
        var ray0: Point = .zero;
        var ray1: Point = .zero;
        self.quadPerpRay(quad, quad_points.mid_t, &ray1, &ray0, null);
        const stroke_copy = quad_points.quad;
        const ray = [2]Point{ ray0, ray1 };
        return self.strokeCloseEnough(&stroke_copy, &ray, quad_points);
    }

    // Given a point on the curve and its derivative, scale the derivative by the radius, and
    // compute the perpendicular point and its tangent.
    fn setRayPoints(
        self: *const PathStroker,
        tp: Point,
        dxy: *Point,
        on_p: *Point,
        tangent: ?*Point,
    ) void {
        if (!dxy.setLength(self.radius)) {
            dxy.* = Point.fromXy(self.radius, 0.0);
        }

        const axis_flip: f32 = @floatFromInt(@backingInt(self.stroke_type)); // go opposite ways for outer, inner
        on_p.x = tp.x + axis_flip * dxy.y;
        on_p.y = tp.y - axis_flip * dxy.x;

        if (tangent) |t| {
            t.x = on_p.x + dxy.x;
            t.y = on_p.y + dxy.y;
        }
    }

    // Given a quad and t, return the point on curve,
    // its perpendicular, and the perpendicular tangent.
    fn quadPerpRay(
        self: *const PathStroker,
        quad: *const [3]Point,
        t: f32,
        tp: *Point,
        on_p: *Point,
        tangent: ?*Point,
    ) void {
        tp.* = path_geometry.evalQuadAt(quad, t);
        var dxy = path_geometry.evalQuadTangentAt(quad, t);

        if (isZeroPt(dxy)) {
            dxy = sub(quad[2], quad[0]);
        }

        self.setRayPoints(tp.*, &dxy, on_p, tangent);
    }

    fn addDegenerateLine(self: *PathStroker, arena: Allocator, quad_points: *const QuadConstruct) Allocator.Error!void {
        if (self.stroke_type == .outer) {
            try self.outer.lineTo(arena, quad_points.quad[2].x, quad_points.quad[2].y);
        } else {
            try self.inner.lineTo(arena, quad_points.quad[2].x, quad_points.quad[2].y);
        }
    }

    fn strokeCloseEnough(
        self: *const PathStroker,
        stroke_quad: *const [3]Point,
        ray: *const [2]Point,
        quad_points: *QuadConstruct,
    ) ResultType {
        const half: f32 = 0.5; // NormalizedF32::new_clamped(0.5)
        const stroke_mid = path_geometry.evalQuadAt(stroke_quad, half);
        // measure the distance from the curve to the quad-stroke midpoint, compare to radius
        if (pointsWithinDist(ray[0], stroke_mid, self.inv_res_scale)) {
            // if the difference is small
            if (sharpAngle(&quad_points.quad)) {
                return .split;
            }

            return .quad;
        }

        // measure the distance to quad's bounds (quick reject)
        // an alternative : look for point in triangle
        if (!ptInQuadBounds(stroke_quad, ray[0], self.inv_res_scale)) {
            // if far, subdivide
            return .split;
        }

        // measure the curve ray distance to the quad-stroke_quad
        var roots = path_geometry.newTValues();
        const roots_found = intersectQuadRay(ray, stroke_quad, &roots);
        if (roots_found.len != 1) {
            return .split;
        }

        const quad_pt = path_geometry.evalQuadAt(stroke_quad, roots_found[0]);
        const err_dist = self.inv_res_scale * (1.0 - @abs(roots_found[0] - 0.5) * 2.0);
        if (pointsWithinDist(ray[0], quad_pt, err_dist)) {
            // if the difference is small, we're done
            if (sharpAngle(&quad_points.quad)) {
                return .split;
            }

            return .quad;
        }

        // otherwise, subdivide
        return .split;
    }

    // Find the intersection of the stroke_quad tangents to construct a stroke_quad quad.
    // Return whether the stroke_quad is a degenerate (a line), a quad, or must be split.
    // Optionally compute the quad's control point.
    fn intersectRay(
        self: *const PathStroker,
        intersect_ray_type: IntersectRayType,
        quad_points: *QuadConstruct,
    ) ResultType {
        const start = quad_points.quad[0];
        const end = quad_points.quad[2];
        const a_len = sub(quad_points.tangent_start, start);
        const b_len = sub(quad_points.tangent_end, end);

        // Slopes match when denom goes to zero:
        //                   axLen / ayLen ==                   bxLen / byLen
        // (ayLen * byLen) * axLen / ayLen == (ayLen * byLen) * bxLen / byLen
        //          byLen  * axLen         ==  ayLen          * bxLen
        //          byLen  * axLen         -   ayLen          * bxLen         ( == denom )
        const denom = a_len.cross(b_len);
        if (denom == 0.0 or !std.math.isFinite(denom)) {
            quad_points.opposite_tangents = a_len.dot(b_len) < 0.0;
            return .degenerate;
        }

        quad_points.opposite_tangents = false;
        const ab0 = sub(start, end);
        var numer_a = b_len.cross(ab0);
        const numer_b = a_len.cross(ab0);
        if ((numer_a >= 0.0) == (numer_b >= 0.0)) {
            // if the control point is outside the quad ends

            // if the perpendicular distances from the quad points to the opposite tangent line
            // are small, a straight line is good enough
            const dist1 = ptToLine(start, end, quad_points.tangent_end);
            const dist2 = ptToLine(end, start, quad_points.tangent_start);
            if (@max(dist1, dist2) <= self.inv_res_scale_squared) {
                return .degenerate;
            }

            return .split;
        }

        // check to see if the denominator is teeny relative to the numerator
        // if the offset by one will be lost, the ratio is too large
        numer_a /= denom;
        const valid_divide = numer_a > numer_a - 1.0;
        if (valid_divide) {
            if (intersect_ray_type == .ctrl_pt) {
                // the intersection of the tangents need not be on the tangent segment
                // so 0 <= numer_a <= 1 is not necessarily true
                quad_points.quad[1].x =
                    start.x * (1.0 - numer_a) + quad_points.tangent_start.x * numer_a;
                quad_points.quad[1].y =
                    start.y * (1.0 - numer_a) + quad_points.tangent_start.y * numer_a;
            }

            return .quad;
        }

        quad_points.opposite_tangents = a_len.dot(b_len) < 0.0;

        // if the lines are parallel, straight line is good enough
        return .degenerate;
    }

    // Given a cubic and a t-range, determine if the stroke can be described by a quadratic.
    fn tangentsMeet(self: *PathStroker, cubic: *const [4]Point, quad_points: *QuadConstruct) ResultType {
        self.cubicQuadEnds(cubic, quad_points);
        return self.intersectRay(.result_type, quad_points);
    }

    fn finish(self: *PathStroker, arena: Allocator, is_line: bool) Allocator.Error!?Path {
        try self.finishContour(arena, false, is_line);

        // Swap out the outer builder.
        var buf: PathBuilder = .init;
        std.mem.swap(PathBuilder, &self.outer, &buf);

        return buf.finish(arena);
    }

    fn hasOnlyMoveTo(self: *const PathStroker) bool {
        return self.segment_count == 0;
    }

    fn isCurrentContourEmpty(self: *const PathStroker) bool {
        return self.inner.isZeroLengthSincePoint(0) and
            self.outer.isZeroLengthSincePoint(self.first_outer_pt_index_in_contour);
    }
};

fn capFactory(cap: LineCap) CapProc {
    return switch (cap) {
        .butt => buttCapper,
        .round => roundCapper,
        .square => squareCapper,
    };
}

fn isButtCapper(p: CapProc) bool {
    return p == @as(CapProc, buttCapper);
}

fn buttCapper(arena: Allocator, _: Point, _: Point, stop: Point, _: ?*const PathBuilder, path: *PathBuilder) Allocator.Error!void {
    try path.lineTo(arena, stop.x, stop.y);
}

fn roundCapper(
    arena: Allocator,
    pivot: Point,
    normal: Point,
    stop: Point,
    _: ?*const PathBuilder,
    path: *PathBuilder,
) Allocator.Error!void {
    var parallel = normal;
    parallel.rotateCw();

    const projected_center = add(pivot, parallel);

    try path.conicPointsTo(
        arena,
        add(projected_center, normal),
        projected_center,
        scalar_root_2_over_2,
    );
    try path.conicPointsTo(arena, sub(projected_center, normal), stop, scalar_root_2_over_2);
}

fn squareCapper(
    arena: Allocator,
    pivot: Point,
    normal: Point,
    stop: Point,
    other_path: ?*const PathBuilder,
    path: *PathBuilder,
) Allocator.Error!void {
    var parallel = normal;
    parallel.rotateCw();

    if (other_path != null) {
        try path.setLastPoint(arena, Point.fromXy(
            pivot.x + normal.x + parallel.x,
            pivot.y + normal.y + parallel.y,
        ));
        try path.lineTo(
            arena,
            pivot.x - normal.x + parallel.x,
            pivot.y - normal.y + parallel.y,
        );
    } else {
        try path.lineTo(
            arena,
            pivot.x + normal.x + parallel.x,
            pivot.y + normal.y + parallel.y,
        );
        try path.lineTo(
            arena,
            pivot.x - normal.x + parallel.x,
            pivot.y - normal.y + parallel.y,
        );
        try path.lineTo(arena, stop.x, stop.y);
    }
}

fn joinFactory(join: LineJoin) JoinProc {
    return switch (join) {
        .miter => miterJoiner,
        .miter_clip => miterClipJoiner,
        .round => roundJoiner,
        .bevel => bevelJoiner,
    };
}

fn isClockwise(before: Point, after: Point) bool {
    return before.x * after.y > before.y * after.x;
}

const AngleType = enum {
    nearly180,
    sharp,
    shallow,
    nearly_line,
};

fn dotToAngleType(dot: f32) AngleType {
    if (dot >= 0.0) {
        // shallow or line
        if (isNearlyZero(1.0 - dot)) {
            return .nearly_line;
        } else {
            return .shallow;
        }
    } else {
        // sharp or 180
        if (isNearlyZero(1.0 + dot)) {
            return .nearly180;
        } else {
            return .sharp;
        }
    }
}

fn handleInnerJoin(arena: Allocator, pivot: Point, after: Point, inner: *PathBuilder) Allocator.Error!void {
    // In the degenerate case that the stroke radius is larger than our segments
    // just connecting the two inner segments may "show through" as a funny
    // diagonal. To pseudo-fix this, we go through the pivot point. This adds
    // an extra point/edge, but I can't see a cheap way to know when this is
    // not needed :(
    try inner.lineTo(arena, pivot.x, pivot.y);

    try inner.lineTo(arena, pivot.x - after.x, pivot.y - after.y);
}

fn bevelJoiner(
    arena: Allocator,
    before_unit_normal: Point,
    pivot: Point,
    after_unit_normal: Point,
    radius: f32,
    _: f32,
    _: bool,
    _: bool,
    builders: *SwappableBuilders,
) Allocator.Error!void {
    var after = after_unit_normal.scaled(radius);

    if (!isClockwise(before_unit_normal, after_unit_normal)) {
        builders.swap();
        after = neg(after);
    }

    try builders.outer.lineTo(arena, pivot.x + after.x, pivot.y + after.y);
    try handleInnerJoin(arena, pivot, after, builders.inner);
}

fn roundJoiner(
    arena: Allocator,
    before_unit_normal: Point,
    pivot: Point,
    after_unit_normal: Point,
    radius: f32,
    _: f32,
    _: bool,
    _: bool,
    builders: *SwappableBuilders,
) Allocator.Error!void {
    const dot_prod = before_unit_normal.dot(after_unit_normal);
    const angle_type = dotToAngleType(dot_prod);

    if (angle_type == .nearly_line) {
        return;
    }

    var before = before_unit_normal;
    var after = after_unit_normal;
    var dir: PathDirection = .cw;

    if (!isClockwise(before, after)) {
        builders.swap();
        before = neg(before);
        after = neg(after);
        dir = .ccw;
    }

    const ts = Transform.fromRow(radius, 0.0, 0.0, radius, pivot.x, pivot.y);

    var conics: [5]path_geometry.Conic = undefined;
    if (path_geometry.Conic.buildUnitArc(before, after, dir, ts, &conics)) |conic_list| {
        for (conic_list) |conic| {
            try builders.outer.conicPointsTo(arena, conic.points[1], conic.points[2], conic.weight);
        }

        after.scale(radius);
        try handleInnerJoin(arena, pivot, after, builders.inner);
    }
}

fn miterJoiner(
    arena: Allocator,
    before_unit_normal: Point,
    pivot: Point,
    after_unit_normal: Point,
    radius: f32,
    inv_miter_limit: f32,
    prev_is_line: bool,
    curr_is_line: bool,
    builders: *SwappableBuilders,
) Allocator.Error!void {
    try miterJoinerInner(
        arena,
        before_unit_normal,
        pivot,
        after_unit_normal,
        radius,
        inv_miter_limit,
        false,
        prev_is_line,
        curr_is_line,
        builders,
    );
}

fn miterClipJoiner(
    arena: Allocator,
    before_unit_normal: Point,
    pivot: Point,
    after_unit_normal: Point,
    radius: f32,
    inv_miter_limit: f32,
    prev_is_line: bool,
    curr_is_line: bool,
    builders: *SwappableBuilders,
) Allocator.Error!void {
    try miterJoinerInner(
        arena,
        before_unit_normal,
        pivot,
        after_unit_normal,
        radius,
        inv_miter_limit,
        true,
        prev_is_line,
        curr_is_line,
        builders,
    );
}

fn miterJoinerInner(
    arena: Allocator,
    before_unit_normal: Point,
    pivot: Point,
    after_unit_normal: Point,
    radius: f32,
    inv_miter_limit: f32,
    miter_clip: bool,
    prev_is_line: bool,
    curr_is_line_in: bool,
    builders: *SwappableBuilders,
) Allocator.Error!void {
    var curr_is_line = curr_is_line_in;

    // negate the dot since we're using normals instead of tangents
    const dot_prod = before_unit_normal.dot(after_unit_normal);
    const angle_type = dotToAngleType(dot_prod);
    var before = before_unit_normal;
    var after = after_unit_normal;
    var mid: Point = undefined;

    if (angle_type == .nearly_line) {
        return;
    }

    if (angle_type == .nearly180) {
        curr_is_line = false;
        mid = sub(after, before).scaled(radius / 2.0);
        try doBluntOrClipped(
            arena,
            builders,
            pivot,
            radius,
            prev_is_line,
            curr_is_line,
            before,
            mid,
            after,
            inv_miter_limit,
            miter_clip,
        );
        return;
    }

    const ccw = !isClockwise(before, after);
    if (ccw) {
        builders.swap();
        before = neg(before);
        after = neg(after);
    }

    // Before we enter the world of square-roots and divides,
    // check if we're trying to join an upright right angle
    // (common case for stroking rectangles). If so, special case
    // that (for speed an accuracy).
    // Note: we only need to check one normal if dot==0
    if (dot_prod == 0.0 and inv_miter_limit <= scalar_root_2_over_2) {
        mid = add(before, after).scaled(radius);
        try doMiter(
            arena,
            builders,
            pivot,
            radius,
            prev_is_line,
            curr_is_line,
            mid,
            after,
        );
        return;
    }

    // choose the most accurate way to form the initial mid-vector
    if (angle_type == .sharp) {
        mid = Point.fromXy(after.y - before.y, before.x - after.x);
        if (ccw) {
            mid = neg(mid);
        }
    } else {
        mid = Point.fromXy(before.x + after.x, before.y + after.y);
    }

    // midLength = radius / sinHalfAngle
    // if (midLength > miterLimit * radius) abort
    // if (radius / sinHalf > miterLimit * radius) abort
    // if (1 / sinHalf > miterLimit) abort
    // if (1 / miterLimit > sinHalf) abort
    // My dotProd is opposite sign, since it is built from normals and not tangents
    // hence 1 + dot instead of 1 - dot in the formula
    const sin_half_angle = @sqrt((1.0 + dot_prod) * 0.5);
    if (sin_half_angle < inv_miter_limit) {
        curr_is_line = false;
        try doBluntOrClipped(
            arena,
            builders,
            pivot,
            radius,
            prev_is_line,
            curr_is_line,
            before,
            mid,
            after,
            inv_miter_limit,
            miter_clip,
        );
        return;
    }

    _ = mid.setLength(radius / sin_half_angle);
    try doMiter(
        arena,
        builders,
        pivot,
        radius,
        prev_is_line,
        curr_is_line,
        mid,
        after,
    );
}

fn doBluntOrClipped(
    arena: Allocator,
    builders: *SwappableBuilders,
    pivot: Point,
    radius: f32,
    prev_is_line: bool,
    curr_is_line: bool,
    before_in: Point,
    mid_in: Point,
    after_in: Point,
    inv_miter_limit: f32,
    miter_clip: bool,
) Allocator.Error!void {
    var before = before_in;
    var mid = mid_in;
    var after = after_in;

    after.scale(radius);

    if (miter_clip) {
        _ = mid.normalize();

        const cos_beta = before.dot(mid);
        const sin_beta = before.cross(mid);

        const x: f32 = if (@abs(sin_beta) <= scalar_nearly_zero)
            1.0 / inv_miter_limit
        else
            ((1.0 / inv_miter_limit) - cos_beta) / sin_beta;

        before.scale(radius);

        var before_tangent = before;
        before_tangent.rotateCw();

        var after_tangent = after;
        after_tangent.rotateCcw();

        const c1 = add(add(pivot, before), before_tangent.scaled(x));
        const c2 = add(add(pivot, after), after_tangent.scaled(x));

        if (prev_is_line) {
            try builders.outer.setLastPoint(arena, c1);
        } else {
            try builders.outer.lineTo(arena, c1.x, c1.y);
        }

        try builders.outer.lineTo(arena, c2.x, c2.y);
    }

    if (!curr_is_line) {
        try builders.outer.lineTo(arena, pivot.x + after.x, pivot.y + after.y);
    }

    try handleInnerJoin(arena, pivot, after, builders.inner);
}

fn doMiter(
    arena: Allocator,
    builders: *SwappableBuilders,
    pivot: Point,
    radius: f32,
    prev_is_line: bool,
    curr_is_line: bool,
    mid: Point,
    after_in: Point,
) Allocator.Error!void {
    var after = after_in;
    after.scale(radius);

    if (prev_is_line) {
        try builders.outer.setLastPoint(arena, Point.fromXy(pivot.x + mid.x, pivot.y + mid.y));
    } else {
        try builders.outer.lineTo(arena, pivot.x + mid.x, pivot.y + mid.y);
    }

    if (!curr_is_line) {
        try builders.outer.lineTo(arena, pivot.x + after.x, pivot.y + after.y);
    }

    try handleInnerJoin(arena, pivot, after, builders.inner);
}

fn setNormalUnitNormal(
    before: Point,
    after: Point,
    scale: f32,
    radius: f32,
    normal: *Point,
    unit_normal: *Point,
) bool {
    if (!unit_normal.setNormalize((after.x - before.x) * scale, (after.y - before.y) * scale)) {
        return false;
    }

    unit_normal.rotateCcw();
    normal.* = unit_normal.scaled(radius);
    return true;
}

fn setNormalUnitNormal2(
    vec: Point,
    radius: f32,
    normal: *Point,
    unit_normal: *Point,
) bool {
    if (!unit_normal.setNormalize(vec.x, vec.y)) {
        return false;
    }

    unit_normal.rotateCcw();
    normal.* = unit_normal.scaled(radius);
    return true;
}

const QuadConstruct = struct {
    // The state of the quad stroke under construction.
    quad: [3]Point = .{ .zero, .zero, .zero }, // the stroked quad parallel to the original curve
    tangent_start: Point = .zero, // a point tangent to quad[0]
    tangent_end: Point = .zero, // a point tangent to quad[2]
    start_t: f32 = 0.0, // a segment of the original curve
    mid_t: f32 = 0.0,
    end_t: f32 = 0.0,
    start_set: bool = false, // state to share common points across structs
    end_set: bool = false,
    opposite_tangents: bool = false, // set if coincident tangents have opposite directions

    // return false if start and end are too close to have a unique middle
    fn init(self: *QuadConstruct, start: f32, end: f32) bool {
        self.start_t = start;
        self.mid_t = scalar.normalizedClamped((start + end) * 0.5);
        self.end_t = end;
        self.start_set = false;
        self.end_set = false;
        return self.start_t < self.mid_t and self.mid_t < self.end_t;
    }

    fn initWithStart(self: *QuadConstruct, parent: *const QuadConstruct) bool {
        if (!self.init(parent.start_t, parent.mid_t)) {
            return false;
        }

        self.quad[0] = parent.quad[0];
        self.tangent_start = parent.tangent_start;
        self.start_set = true;
        return true;
    }

    fn initWithEnd(self: *QuadConstruct, parent: *const QuadConstruct) bool {
        if (!self.init(parent.mid_t, parent.end_t)) {
            return false;
        }

        self.quad[2] = parent.quad[2];
        self.tangent_end = parent.tangent_end;
        self.end_set = true;
        return true;
    }
};

const ReductionResult = struct {
    point: Point,
    kind: ReductionType,
};

fn checkQuadLinear(quad: *const [3]Point) ReductionResult {
    const degenerate_ab = degenerateVector(sub(quad[1], quad[0]));
    const degenerate_bc = degenerateVector(sub(quad[2], quad[1]));
    if (degenerate_ab and degenerate_bc) {
        return .{ .point = .zero, .kind = .point };
    }

    if (degenerate_ab or degenerate_bc) {
        return .{ .point = .zero, .kind = .line };
    }

    if (!quadInLine(quad)) {
        return .{ .point = .zero, .kind = .quad };
    }

    const t = path_geometry.findQuadMaxCurvature(quad);
    if (t == 0.0 or t == 1.0) {
        return .{ .point = .zero, .kind = .line };
    }

    return .{
        .point = path_geometry.evalQuadAt(quad, t),
        .kind = .degenerate,
    };
}

fn degenerateVector(v: Point) bool {
    return !canNormalize(v);
}

/// `Point::can_normalize`: both values are finite and at least one is not zero.
fn canNormalize(v: Point) bool {
    return std.math.isFinite(v.x) and std.math.isFinite(v.y) and (v.x != 0.0 or v.y != 0.0);
}

/// Given quad, see if all there points are in a line.
/// Return true if the inside point is close to a line connecting the outermost points.
///
/// Find the outermost point by looking for the largest difference in X or Y.
/// Since the XOR of the indices is 3  (0 ^ 1 ^ 2)
/// the missing index equals: outer_1 ^ outer_2 ^ 3.
fn quadInLine(quad: *const [3]Point) bool {
    var pt_max: f32 = -1.0;
    var outer1: usize = 0;
    var outer2: usize = 0;
    for (0..2) |index| {
        for ((index + 1)..3) |inner| {
            const test_diff = sub(quad[inner], quad[index]);
            const test_max = @max(@abs(test_diff.x), @abs(test_diff.y));
            if (pt_max < test_max) {
                outer1 = index;
                outer2 = inner;
                pt_max = test_max;
            }
        }
    }

    std.debug.assert(outer1 <= 1);
    std.debug.assert(outer2 >= 1 and outer2 <= 2);
    std.debug.assert(outer1 < outer2);

    const mid = outer1 ^ outer2 ^ 3;
    const curvature_slop: f32 = 0.000005; // this multiplier is pulled out of the air
    const line_slop = pt_max * pt_max * curvature_slop;
    return ptToLine(quad[mid], quad[outer1], quad[outer2]) <= line_slop;
}

// returns the distance squared from the point to the line
fn ptToLine(pt: Point, line_start: Point, line_end: Point) f32 {
    const dxy = sub(line_end, line_start);
    const ab0 = sub(pt, line_start);
    const numer = dxy.dot(ab0);
    const denom = dxy.dot(dxy);
    const t = numer / denom;
    if (t >= 0.0 and t <= 1.0) {
        const hit = Point.fromXy(
            line_start.x * (1.0 - t) + line_end.x * t,
            line_start.y * (1.0 - t) + line_end.y * t,
        );
        return hit.distanceToSqd(pt);
    } else {
        return pt.distanceToSqd(line_start);
    }
}

// Intersect the line with the quad and return the t values on the quad where the line crosses.
fn intersectQuadRay(
    line: *const [2]Point,
    quad: *const [3]Point,
    roots: *[3]f32,
) []const f32 {
    const vec = sub(line[1], line[0]);
    var r: [3]f32 = undefined;
    for (0..3) |n| {
        r[n] = (quad[n].y - line[0].y) * vec.x - (quad[n].x - line[0].x) * vec.y;
    }
    var a = r[2];
    var b = r[1];
    const c = r[0];
    a += c - 2.0 * b; // A = a - 2*b + c
    b -= c; // B = -(b - c)

    const len = path_geometry.findUnitQuadRoots(a, 2.0 * b, c, roots);
    return roots[0..len];
}

fn pointsWithinDist(near_pt: Point, far_pt: Point, limit: f32) bool {
    return near_pt.distanceToSqd(far_pt) <= limit * limit;
}

fn sharpAngle(quad: *const [3]Point) bool {
    var smaller = sub(quad[1], quad[0]);
    var larger = sub(quad[1], quad[2]);
    const smaller_len = smaller.lengthSqd();
    var larger_len = larger.lengthSqd();
    if (smaller_len > larger_len) {
        std.mem.swap(Point, &smaller, &larger);
        larger_len = smaller_len;
    }

    if (!smaller.setLength(larger_len)) {
        return false;
    }

    const dot = smaller.dot(larger);
    return dot > 0.0;
}

// Return true if the point is close to the bounds of the quad. This is used as a quick reject.
fn ptInQuadBounds(quad: *const [3]Point, pt: Point, inv_res_scale: f32) bool {
    const x_min = @min(@min(quad[0].x, quad[1].x), quad[2].x);
    if (pt.x + inv_res_scale < x_min) {
        return false;
    }

    const x_max = @max(@max(quad[0].x, quad[1].x), quad[2].x);
    if (pt.x - inv_res_scale > x_max) {
        return false;
    }

    const y_min = @min(@min(quad[0].y, quad[1].y), quad[2].y);
    if (pt.y + inv_res_scale < y_min) {
        return false;
    }

    const y_max = @max(@max(quad[0].y, quad[1].y), quad[2].y);
    if (pt.y - inv_res_scale > y_max) {
        return false;
    }

    return true;
}

fn checkCubicLinear(
    cubic: *const [4]Point,
    reduction: *[3]Point,
    tangent_pt: ?*Point,
) ReductionType {
    const degenerate_ab = degenerateVector(sub(cubic[1], cubic[0]));
    const degenerate_bc = degenerateVector(sub(cubic[2], cubic[1]));
    const degenerate_cd = degenerateVector(sub(cubic[3], cubic[2]));
    if (degenerate_ab and degenerate_bc and degenerate_cd) {
        return .point;
    }

    const degenerate_count = @as(u8, @intFromBool(degenerate_ab)) +
        @as(u8, @intFromBool(degenerate_bc)) +
        @as(u8, @intFromBool(degenerate_cd));
    if (degenerate_count == 2) {
        return .line;
    }

    if (!cubicInLine(cubic)) {
        if (tangent_pt) |tp| {
            tp.* = if (degenerate_ab) cubic[2] else cubic[1];
        }

        return .quad;
    }

    var t_values_buf: [3]f32 = .{ 0.0, 0.0, 0.0 };
    const t_values = path_geometry.findCubicMaxCurvature(cubic, &t_values_buf);
    var r_count: usize = 0;
    // Now loop over the t-values, and reject any that evaluate to either end-point
    for (t_values) |t| {
        if (0.0 >= t or t >= 1.0) {
            continue;
        }

        reduction[r_count] = path_geometry.evalCubicPosAt(cubic, t);
        if (!eqPt(reduction[r_count], cubic[0]) and !eqPt(reduction[r_count], cubic[3])) {
            r_count += 1;
        }
    }

    return switch (r_count) {
        0 => .line,
        1 => .degenerate,
        2 => .degenerate2,
        3 => .degenerate3,
        else => unreachable,
    };
}

/// Given a cubic, determine if all four points are in a line.
///
/// Return true if the inner points is close to a line connecting the outermost points.
///
/// Find the outermost point by looking for the largest difference in X or Y.
/// Given the indices of the outermost points, and that outer_1 is greater than outer_2,
/// this table shows the index of the smaller of the remaining points:
///
/// ```text
///                   outer_2
///               0    1    2    3
///   outer_1     ----------------
///      0     |  -    2    1    1
///      1     |  -    -    0    0
///      2     |  -    -    -    0
///      3     |  -    -    -    -
/// ```
///
/// If outer_1 == 0 and outer_2 == 1, the smaller of the remaining indices (2 and 3) is 2.
///
/// This table can be collapsed to: (1 + (2 >> outer_2)) >> outer_1
///
/// Given three indices (outer_1 outer_2 mid_1) from 0..3, the remaining index is:
///
/// ```text
/// mid_2 == (outer_1 ^ outer_2 ^ mid_1)
/// ```
fn cubicInLine(cubic: *const [4]Point) bool {
    const Shift = std.math.Log2Int(usize);
    var pt_max: f32 = -1.0;
    var outer1: usize = 0;
    var outer2: usize = 0;
    for (0..3) |index| {
        for ((index + 1)..4) |inner| {
            const test_diff = sub(cubic[inner], cubic[index]);
            const test_max = @max(@abs(test_diff.x), @abs(test_diff.y));
            if (pt_max < test_max) {
                outer1 = index;
                outer2 = inner;
                pt_max = test_max;
            }
        }
    }
    std.debug.assert(outer1 <= 2);
    std.debug.assert(outer2 >= 1 and outer2 <= 3);
    std.debug.assert(outer1 < outer2);
    const mid1 = (1 + (@as(usize, 2) >> @as(Shift, @intCast(outer2)))) >> @as(Shift, @intCast(outer1));
    std.debug.assert(mid1 <= 2);
    std.debug.assert(outer1 != mid1 and outer2 != mid1);
    const mid2 = outer1 ^ outer2 ^ mid1;
    std.debug.assert(mid2 >= 1 and mid2 <= 3);
    std.debug.assert(mid2 != outer1 and mid2 != outer2 and mid2 != mid1);
    const line_slop = pt_max * pt_max * 0.00001; // this multiplier is pulled out of the air

    return ptToLine(cubic[mid1], cubic[outer1], cubic[outer2]) <= line_slop and
        ptToLine(cubic[mid2], cubic[outer1], cubic[outer2]) <= line_slop;
}

// Point arithmetic as Rust's operator impls: `+`, `-`, unary `-`.
fn add(a: Point, b: Point) Point {
    return .{ .x = a.x + b.x, .y = a.y + b.y };
}

fn sub(a: Point, b: Point) Point {
    return .{ .x = a.x - b.x, .y = a.y - b.y };
}

fn neg(a: Point) Point {
    return .{ .x = -a.x, .y = -a.y };
}

/// `Point::is_zero`.
fn isZeroPt(p: Point) bool {
    return p.x == 0.0 and p.y == 0.0;
}

/// `PartialEq` for `Point`.
fn eqPt(a: Point, b: Point) bool {
    return a.x == b.x and a.y == b.y;
}

/// `Scalar::is_nearly_zero`.
fn isNearlyZero(x: f32) bool {
    return @abs(x) <= scalar_nearly_zero;
}

// Tests.

fn expectSegMove(seg: ?PathSegment, x: f32, y: f32) !void {
    const s = seg orelse return error.TestUnexpectedResult;
    switch (s) {
        .move_to => |p| {
            try std.testing.expectEqual(x, p.x);
            try std.testing.expectEqual(y, p.y);
        },
        else => return error.TestUnexpectedResult,
    }
}

fn expectSegLine(seg: ?PathSegment, x: f32, y: f32) !void {
    const s = seg orelse return error.TestUnexpectedResult;
    switch (s) {
        .line_to => |p| {
            try std.testing.expectEqual(x, p.x);
            try std.testing.expectEqual(y, p.y);
        },
        else => return error.TestUnexpectedResult,
    }
}

fn expectSegClose(seg: ?PathSegment) !void {
    const s = seg orelse return error.TestUnexpectedResult;
    switch (s) {
        .close => {},
        else => return error.TestUnexpectedResult,
    }
}

// Make sure that subpath auto-closing is enabled.
test "stroke auto close" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A triangle.
    var pb: PathBuilder = .init;
    try pb.moveTo(arena, 10.0, 10.0);
    try pb.lineTo(arena, 20.0, 50.0);
    try pb.lineTo(arena, 30.0, 10.0);
    try pb.close(arena);
    const path = (try pb.finish(arena)).?;

    const opts = Stroke.default;
    var stroker: PathStroker = .init;
    const stroke_path = (try stroker.stroke(arena, &path, opts, 1.0)).?;

    var iter = stroke_path.segments();
    iter.setAutoClose(true);

    try expectSegMove(iter.next(), 10.485071, 9.878732);
    try expectSegLine(iter.next(), 20.485071, 49.878731);
    try expectSegLine(iter.next(), 20.0, 50.0);
    try expectSegLine(iter.next(), 19.514929, 49.878731);
    try expectSegLine(iter.next(), 29.514929, 9.878732);
    try expectSegLine(iter.next(), 30.0, 10.0);
    try expectSegLine(iter.next(), 30.0, 10.5);
    try expectSegLine(iter.next(), 10.0, 10.5);
    try expectSegLine(iter.next(), 10.0, 10.0);
    try expectSegLine(iter.next(), 10.485071, 9.878732);
    try expectSegClose(iter.next());
    try expectSegMove(iter.next(), 9.3596115, 9.5);
    try expectSegLine(iter.next(), 30.640388, 9.5);
    try expectSegLine(iter.next(), 20.485071, 50.121269);
    try expectSegLine(iter.next(), 19.514929, 50.121269);
    try expectSegLine(iter.next(), 9.514929, 10.121268);
    try expectSegLine(iter.next(), 9.3596115, 9.5);
    try expectSegClose(iter.next());
}

// From skia/tests/StrokeTest.cpp
test "stroke cubic 1" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(arena, 51.0161362, 1511.52478);
    try pb.cubicTo(
        arena,
        51.0161362,
        1511.52478,
        51.0161362,
        1511.52478,
        51.0161362,
        1511.52478,
    );
    const path = (try pb.finish(arena)).?;

    var opts = Stroke.default;
    opts.width = 0.394537568;

    var stroker: PathStroker = .init;
    try std.testing.expect((try stroker.stroke(arena, &path, opts, 1.0)) == null);
}

// From skia/tests/StrokeTest.cpp
test "stroke cubic 2" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(arena, @bitCast(@as(u32, 0x424c1086)), @bitCast(@as(u32, 0x44bcf0cb))); // 51.0161362, 1511.52478
    try pb.cubicTo(
        arena,
        @bitCast(@as(u32, 0x424c107c)),
        @bitCast(@as(u32, 0x44bcf0cb)), // 51.0160980, 1511.52478
        @bitCast(@as(u32, 0x424c10c2)),
        @bitCast(@as(u32, 0x44bcf0cb)), // 51.0163651, 1511.52478
        @bitCast(@as(u32, 0x424c1119)),
        @bitCast(@as(u32, 0x44bcf0ca)), // 51.0166969, 1511.52466
    );
    const path = (try pb.finish(arena)).?;

    var opts = Stroke.default;
    opts.width = 0.394537568;

    var stroker: PathStroker = .init;
    try std.testing.expect((try stroker.stroke(arena, &path, opts, 1.0)) != null);
}

// From skbug.com/6491. The large stroke width can cause numerical instabilities.
test "stroke big" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Skia uses `kStrokeAndFill_Style` here, but we do not support it.

    var pb: PathBuilder = .init;
    try pb.moveTo(arena, @bitCast(@as(u32, 0x46380000)), @bitCast(@as(u32, 0xc6380000))); // 11776, -11776
    try pb.lineTo(arena, @bitCast(@as(u32, 0x46a00000)), @bitCast(@as(u32, 0xc6a00000))); // 20480, -20480
    try pb.lineTo(arena, @bitCast(@as(u32, 0x468c0000)), @bitCast(@as(u32, 0xc68c0000))); // 17920, -17920
    try pb.lineTo(arena, @bitCast(@as(u32, 0x46100000)), @bitCast(@as(u32, 0xc6100000))); // 9216, -9216
    try pb.lineTo(arena, @bitCast(@as(u32, 0x46380000)), @bitCast(@as(u32, 0xc6380000))); // 11776, -11776
    try pb.close(arena);
    const path = (try pb.finish(arena)).?;

    var opts = Stroke.default;
    opts.width = 1.49679073e+10;

    var stroker: PathStroker = .init;
    try std.testing.expect((try stroker.stroke(arena, &path, opts, 1.0)) != null);
}

// From skia/tests/StrokerTest.cpp
test "stroke quad stroker one off" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(arena, @bitCast(@as(u32, 0x43c99223)), @bitCast(@as(u32, 0x42b7417e)));
    try pb.quadTo(
        arena,
        @bitCast(@as(u32, 0x4285d839)),
        @bitCast(@as(u32, 0x43ed6645)),
        @bitCast(@as(u32, 0x43c941c8)),
        @bitCast(@as(u32, 0x42b3ace3)),
    );
    const path = (try pb.finish(arena)).?;

    var opts = Stroke.default;
    opts.width = 164.683548;

    var stroker: PathStroker = .init;
    try std.testing.expect((try stroker.stroke(arena, &path, opts, 1.0)) != null);
}

// From skia/tests/StrokerTest.cpp
test "stroke cubic stroker one off" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var pb: PathBuilder = .init;
    try pb.moveTo(arena, @bitCast(@as(u32, 0x433f5370)), @bitCast(@as(u32, 0x43d1f4b3)));
    try pb.cubicTo(
        arena,
        @bitCast(@as(u32, 0x4331cb76)),
        @bitCast(@as(u32, 0x43ea3340)),
        @bitCast(@as(u32, 0x4388f498)),
        @bitCast(@as(u32, 0x42f7f08d)),
        @bitCast(@as(u32, 0x43f1cd32)),
        @bitCast(@as(u32, 0x42802ec1)),
    );
    const path = (try pb.finish(arena)).?;

    var opts = Stroke.default;
    opts.width = 42.835968;

    var stroker: PathStroker = .init;
    try std.testing.expect((try stroker.stroke(arena, &path, opts, 1.0)) != null);
}
