//! Port of tiny-skia/src/path_geometry.rs: chopping quads and cubics so they
//! are monotonic in X or Y, for the edge builder.

const std = @import("std");
const tiny_path = @import("../path/root.zig");
const Point = tiny_path.Point;
const pg = tiny_path.path_geometry;
const scalar = tiny_path.scalar;

const path64 = @import("path64/mod.zig");
const Point64 = path64.point64.Point64;
const Cubic64 = path64.cubic64.Cubic64;
const line_cubic_intersections = path64.line_cubic_intersections;

pub const newTValues = pg.newTValues;
pub const chopQuadAt = pg.chopQuadAt;
pub const chopCubicAt2 = pg.chopCubicAt2;
pub const findUnitQuadRoots = pg.findUnitQuadRoots;
pub const findCubicMaxCurvature = pg.findCubicMaxCurvature;
pub const CubicCoeff = pg.CubicCoeff;
pub const QuadCoeff = pg.QuadCoeff;

// TODO: return custom type
/// Returns 0 for 1 quad, and 1 for two quads, either way the answer is stored in dst[].
///
/// Guarantees that the 1/2 quads will be monotonic.
pub fn chopQuadAtXExtrema(src: *const [3]Point, dst: *[5]Point) usize {
    const a = src[0].x;
    var b = src[1].x;
    const c = src[2].x;

    if (isNotMonotonic(a, b, c)) {
        if (pg.validUnitDivide(a - b, a - b - b + c)) |t_value| {
            pg.chopQuadAt(src, t_value, dst);

            // flatten double quad extrema
            dst[1].x = dst[2].x;
            dst[3].x = dst[2].x;

            return 1;
        }

        // if we get here, we need to force dst to be monotonic, even though
        // we couldn't compute a unit_divide value (probably underflow).
        b = if (@abs(a - b) < @abs(b - c)) a else c;
    }

    dst[0] = Point.fromXy(a, src[0].y);
    dst[1] = Point.fromXy(b, src[1].y);
    dst[2] = Point.fromXy(c, src[2].y);
    return 0;
}

/// Returns 0 for 1 quad, and 1 for two quads, either way the answer is stored in dst[].
///
/// Guarantees that the 1/2 quads will be monotonic.
pub fn chopQuadAtYExtrema(src: *const [3]Point, dst: *[5]Point) usize {
    const a = src[0].y;
    var b = src[1].y;
    const c = src[2].y;

    if (isNotMonotonic(a, b, c)) {
        if (pg.validUnitDivide(a - b, a - b - b + c)) |t_value| {
            pg.chopQuadAt(src, t_value, dst);

            // flatten double quad extrema
            dst[1].y = dst[2].y;
            dst[3].y = dst[2].y;

            return 1;
        }

        // if we get here, we need to force dst to be monotonic, even though
        // we couldn't compute a unit_divide value (probably underflow).
        b = if (@abs(a - b) < @abs(b - c)) a else c;
    }

    dst[0] = Point.fromXy(src[0].x, a);
    dst[1] = Point.fromXy(src[1].x, b);
    dst[2] = Point.fromXy(src[2].x, c);
    return 0;
}

fn isNotMonotonic(a: f32, b: f32, c: f32) bool {
    const ab = a - b;
    var bc = b - c;
    if (ab < 0.0) {
        bc = -bc;
    }

    return ab == 0.0 or bc < 0.0;
}

pub fn chopCubicAtXExtrema(src: *const [4]Point, dst: *[10]Point) usize {
    var t_values = pg.newTValues();
    const roots = findCubicExtrema(src[0].x, src[1].x, src[2].x, src[3].x, &t_values);

    chopCubicAt(src, roots, dst);
    if (roots.len != 0) {
        // we do some cleanup to ensure our X extrema are flat
        dst[2].x = dst[3].x;
        dst[4].x = dst[3].x;
        if (roots.len == 2) {
            dst[5].x = dst[6].x;
            dst[7].x = dst[6].x;
        }
    }

    return roots.len;
}

/// Given 4 points on a cubic bezier, chop it into 1, 2, 3 beziers such that
/// the resulting beziers are monotonic in Y.
///
/// This is called by the scan converter.
///
/// Depending on what is returned, dst[] is treated as follows:
///
/// - 0: dst[0..3] is the original cubic
/// - 1: dst[0..3] and dst[3..6] are the two new cubics
/// - 2: dst[0..3], dst[3..6], dst[6..9] are the three new cubics
pub fn chopCubicAtYExtrema(src: *const [4]Point, dst: *[10]Point) usize {
    var t_values = pg.newTValues();
    const roots = findCubicExtrema(src[0].y, src[1].y, src[2].y, src[3].y, &t_values);

    chopCubicAt(src, roots, dst);
    if (roots.len != 0) {
        // we do some cleanup to ensure our Y extrema are flat
        dst[2].y = dst[3].y;
        dst[4].y = dst[3].y;
        if (roots.len == 2) {
            dst[5].y = dst[6].y;
            dst[7].y = dst[6].y;
        }
    }

    return roots.len;
}

// Cubic'(t) = At^2 + Bt + C, where
// A = 3(-a + 3(b - c) + d)
// B = 6(a - 2b + c)
// C = 3(b - a)
// Solve for t, keeping only those that fit between 0 < t < 1
fn findCubicExtrema(a: f32, b: f32, c: f32, d: f32, t_values: *[3]f32) []const f32 {
    // we divide A,B,C by 3 to simplify
    const na = d - a + 3.0 * (b - c);
    const nb = 2.0 * (a - b - b + c);
    const nc = b - a;

    const roots = pg.findUnitQuadRoots(na, nb, nc, t_values);
    return t_values[0..roots];
}

// http://code.google.com/p/skia/issues/detail?id=32
//
// This test code would fail when we didn't check the return result of
// valid_unit_divide in SkChopCubicAt(... NormalizedF32Exclusives[], int roots). The reason is
// that after the first chop, the parameters to valid_unit_divide are equal
// (thanks to finite float precision and rounding in the subtracts). Thus
// even though the 2nd NormalizedF32Exclusive looks < 1.0, after we renormalize it, we end
// up with 1.0, hence the need to check and just return the last cubic as
// a degenerate clump of 4 points in the same place.
pub fn chopCubicAt(src: *const [4]Point, t_values: []const f32, dst: []Point) void {
    if (t_values.len == 0) {
        // nothing to chop
        dst[0] = src[0];
        dst[1] = src[1];
        dst[2] = src[2];
        dst[3] = src[3];
    } else {
        var t = t_values[0];
        var tmp: [4]Point = @splat(Point.zero);

        // Reduce the `src` lifetime, so we can use `src = &tmp` later.
        var src_ptr: *const [4]Point = src;

        var dst_offset: usize = 0;
        for (0..t_values.len) |i| {
            pg.chopCubicAt2(src_ptr, t, dst[dst_offset..]);
            if (i == t_values.len - 1) {
                break;
            }

            dst_offset += 3;
            // have src point to the remaining cubic (after the chop)
            tmp[0] = dst[dst_offset + 0];
            tmp[1] = dst[dst_offset + 1];
            tmp[2] = dst[dst_offset + 2];
            tmp[3] = dst[dst_offset + 3];
            src_ptr = &tmp;

            // watch out in case the renormalized t isn't in range
            const n = pg.validUnitDivide(
                t_values[i + 1] - t_values[i],
                1.0 - t_values[i],
            );

            if (n) |nt| {
                t = nt;
            } else {
                // if we can't, just create a degenerate cubic
                dst[dst_offset + 4] = src_ptr[3];
                dst[dst_offset + 5] = src_ptr[3];
                dst[dst_offset + 6] = src_ptr[3];
                break;
            }
        }
    }
}

pub fn chopCubicAtMaxCurvature(
    src: *const [4]Point,
    t_values: *[3]f32,
    dst: []Point,
) usize {
    var roots_buf: [3]f32 = .{ 0.0, 0.0, 0.0 }; // NormalizedF32::ZERO
    const roots = pg.findCubicMaxCurvature(src, &roots_buf);

    // Throw out values not inside 0..1.
    var count: usize = 0;
    for (roots) |root| {
        if (0.0 < root and root < 1.0) {
            t_values[count] = scalar.normalizedExclusiveBounded(root);
            count += 1;
        }
    }

    if (count == 0) {
        for (0..4) |i| {
            dst[i] = src[i];
        }
    } else {
        chopCubicAt(src, t_values[0..count], dst);
    }

    return count + 1;
}

pub fn chopMonoCubicAtX(src: *const [4]Point, x: f32, dst: *[7]Point) bool {
    return cubicDchopAtIntercept(src, x, true, dst);
}

pub fn chopMonoCubicAtY(src: *const [4]Point, y: f32, dst: *[7]Point) bool {
    return cubicDchopAtIntercept(src, y, false, dst);
}

fn cubicDchopAtIntercept(
    src: *const [4]Point,
    intercept: f32,
    is_vertical: bool,
    dst: *[7]Point,
) bool {
    const p64 = [4]Point64{
        Point64.fromPoint(src[0]),
        Point64.fromPoint(src[1]),
        Point64.fromPoint(src[2]),
        Point64.fromPoint(src[3]),
    };

    const cubic = Cubic64.init(p64);
    var roots: [3]f64 = .{ 0.0, 0.0, 0.0 };
    const count = if (is_vertical)
        line_cubic_intersections.verticalIntersect(&cubic, @as(f64, intercept), &roots)
    else
        line_cubic_intersections.horizontalIntersect(&cubic, @as(f64, intercept), &roots);

    if (count > 0) {
        const pair = cubic.chopAt(roots[0]);
        for (0..7) |i| {
            dst[i] = pair.points[i].toPoint();
        }

        return true;
    } else {
        return false;
    }
}

test "chopCubicAtYExtrema 1" {
    const src = [4]Point{
        Point.fromXy(10.0, 20.0),
        Point.fromXy(67.0, 437.0),
        Point.fromXy(298.0, 213.0),
        Point.fromXy(401.0, 214.0),
    };

    var dst: [10]Point = @splat(Point.zero);
    const n = chopCubicAtYExtrema(&src, &dst);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqual(Point.fromXy(10.0, 20.0), dst[0]);
    try std.testing.expectEqual(Point.fromXy(37.508274, 221.24475), dst[1]);
    try std.testing.expectEqual(Point.fromXy(105.541855, 273.19803), dst[2]);
    try std.testing.expectEqual(Point.fromXy(180.15599, 273.19803), dst[3]);
    try std.testing.expectEqual(Point.fromXy(259.80502, 273.19803), dst[4]);
    try std.testing.expectEqual(Point.fromXy(346.9527, 213.99666), dst[5]);
    try std.testing.expectEqual(Point.fromXy(400.30844, 213.99666), dst[6]);
    try std.testing.expectEqual(Point.fromXy(400.53958, 213.99666), dst[7]);
    try std.testing.expectEqual(Point.fromXy(400.7701, 213.99777), dst[8]);
    try std.testing.expectEqual(Point.fromXy(401.0, 214.0), dst[9]);
}
