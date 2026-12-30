//! Port of tiny-skia/path/src/path_geometry.rs: quads, cubics and conics,
//! their roots, extrema and chopping. Mainly for internal use.
const std = @import("std");
const scalar = @import("scalar.zig");
const root = @import("root.zig");
const Point = root.Point;
const Transform = @import("transform.zig").Transform;
const PathDirection = @import("path_builder.zig").PathDirection;

const f32x2 = scalar.f32x2;

/// `eval(t) == A * t^2 + B * t + C`.
pub const QuadCoeff = struct {
    a: f32x2,
    b: f32x2,
    c: f32x2,

    pub fn fromPoints(points: *const [3]Point) QuadCoeff {
        const c = points[0].toF32x2();
        const p1 = points[1].toF32x2();
        const p2 = points[2].toF32x2();
        const b = times2(p1 - c);
        const a = p2 - times2(p1) + c;
        return .{ .a = a, .b = b, .c = c };
    }

    pub fn eval(self: QuadCoeff, t: f32x2) f32x2 {
        return (self.a * t + self.b) * t + self.c;
    }
};

pub const CubicCoeff = struct {
    a: f32x2,
    b: f32x2,
    c: f32x2,
    d: f32x2,

    pub fn fromPoints(points: *const [4]Point) CubicCoeff {
        const p0 = points[0].toF32x2();
        const p1 = points[1].toF32x2();
        const p2 = points[2].toF32x2();
        const p3 = points[3].toF32x2();
        const three: f32x2 = @splat(3.0);
        return .{
            .a = p3 + three * (p1 - p2) - p0,
            .b = three * (p2 - times2(p1) + p0),
            .c = three * (p1 - p0),
            .d = p0,
        };
    }

    pub fn eval(self: CubicCoeff, t: f32x2) f32x2 {
        return ((self.a * t + self.b) * t + self.c) * t + self.d;
    }
};

/// Three values in (0, 1), each starting at `NormalizedF32Exclusive::ANY`.
pub fn newTValues() [3]f32 {
    return .{ scalar.NORMALIZED_EXCLUSIVE_ANY, scalar.NORMALIZED_EXCLUSIVE_ANY, scalar.NORMALIZED_EXCLUSIVE_ANY };
}

pub fn chopQuadAt(src: []const Point, t: f32, dst: *[5]Point) void {
    const p0 = src[0].toF32x2();
    const p1 = src[1].toF32x2();
    const p2 = src[2].toF32x2();
    const tt: f32x2 = @splat(t);
    const p01 = interp(p0, p1, tt);
    const p12 = interp(p1, p2, tt);
    dst[0] = Point.fromF32x2(p0);
    dst[1] = Point.fromF32x2(p01);
    dst[2] = Point.fromF32x2(interp(p01, p12, tt));
    dst[3] = Point.fromF32x2(p12);
    dst[4] = Point.fromF32x2(p2);
}

// From Numerical Recipes in C.
//
// Q = -1/2 (B + sign(B) sqrt[B*B - 4*A*C])
// x1 = Q / A
// x2 = C / Q
pub fn findUnitQuadRoots(a: f32, b: f32, c: f32, roots: *[3]f32) usize {
    if (a == 0.0) {
        if (validUnitDivide(-c, b)) |r| {
            roots[0] = r;
            return 1;
        } else {
            return 0;
        }
    }

    // Use doubles so we don't overflow temporarily trying to compute R.
    var dr: f64 = @as(f64, b) * @as(f64, b) - 4.0 * @as(f64, a) * @as(f64, c);
    if (dr < 0.0) {
        return 0;
    }
    dr = @sqrt(dr);
    const r: f32 = @floatCast(dr);
    if (!std.math.isFinite(r)) {
        return 0;
    }

    const q = if (b < 0.0) -(b - r) / 2.0 else -(b + r) / 2.0;

    var roots_offset: usize = 0;
    if (validUnitDivide(q, a)) |v| {
        roots[roots_offset] = v;
        roots_offset += 1;
    }
    if (validUnitDivide(c, q)) |v| {
        roots[roots_offset] = v;
        roots_offset += 1;
    }

    if (roots_offset == 2) {
        if (roots[0] > roots[1]) {
            std.mem.swap(f32, &roots[0], &roots[1]);
        } else if (roots[0] == roots[1]) {
            // Nearly-equal? Skip the double root.
            roots_offset -= 1;
        }
    }

    return roots_offset;
}

pub fn chopCubicAt2(src: *const [4]Point, t: f32, dst: []Point) void {
    const p0 = src[0].toF32x2();
    const p1 = src[1].toF32x2();
    const p2 = src[2].toF32x2();
    const p3 = src[3].toF32x2();
    const tt: f32x2 = @splat(t);

    const ab = interp(p0, p1, tt);
    const bc = interp(p1, p2, tt);
    const cd = interp(p2, p3, tt);
    const abc = interp(ab, bc, tt);
    const bcd = interp(bc, cd, tt);
    const abcd = interp(abc, bcd, tt);

    dst[0] = Point.fromF32x2(p0);
    dst[1] = Point.fromF32x2(ab);
    dst[2] = Point.fromF32x2(abc);
    dst[3] = Point.fromF32x2(abcd);
    dst[4] = Point.fromF32x2(bcd);
    dst[5] = Point.fromF32x2(cd);
    dst[6] = Point.fromF32x2(p3);
}

// Quad'(t) = At + B, where
// A = 2(a - 2b + c)
// B = 2(b - a)
// Solve for t, only if it fits between 0 < t < 1.
pub fn findQuadExtrema(a: f32, b: f32, c: f32) ?f32 {
    // At + B == 0
    // t = -B / A
    return validUnitDivide(a - b, a - b - b + c);
}

pub fn validUnitDivide(numer_in: f32, denom_in: f32) ?f32 {
    var numer = numer_in;
    var denom = denom_in;
    if (numer < 0.0) {
        numer = -numer;
        denom = -denom;
    }

    if (denom == 0.0 or numer == 0.0 or numer >= denom) {
        return null;
    }

    const r = numer / denom;
    return scalar.normalizedExclusive(r);
}

fn interp(v0: f32x2, v1: f32x2, t: f32x2) f32x2 {
    return v0 + (v1 - v0) * t;
}

fn times2(value: f32x2) f32x2 {
    return value + value;
}

// F(t)    = a (1 - t) ^ 2 + 2 b t (1 - t) + c t ^ 2
// F'(t)   = 2 (b - a) + 2 (a - 2b + c) t
// F''(t)  = 2 (a - 2b + c)
//
// A = 2 (b - a)
// B = 2 (a - 2b + c)
//
// Maximum curvature for a quadratic means solving
// Fx' Fx'' + Fy' Fy'' = 0
//
// t = - (Ax Bx + Ay By) / (Bx ^ 2 + By ^ 2)
pub fn findQuadMaxCurvature(src: *const [3]Point) f32 {
    const ax = src[1].x - src[0].x;
    const ay = src[1].y - src[0].y;

    const bx = src[0].x - src[1].x - src[1].x + src[2].x;
    const by = src[0].y - src[1].y - src[1].y + src[2].y;

    var numer = -(ax * bx + ay * by);
    var denom = bx * bx + by * by;
    if (denom < 0.0) {
        numer = -numer;
        denom = -denom;
    }

    if (numer <= 0.0) {
        return 0.0;
    }

    if (numer >= denom) {
        // Also catches denom=0.
        return 1.0;
    }

    const t = numer / denom;
    // `t` is in (0, 1) here, so this does not fail; NaN gives zero.
    return scalar.normalized(t) orelse 0.0;
}

pub fn evalQuadAt(src: *const [3]Point, t: f32) Point {
    return Point.fromF32x2(QuadCoeff.fromPoints(src).eval(@splat(t)));
}

pub fn evalQuadTangentAt(src: *const [3]Point, tol: f32) Point {
    // The derivative equation is 2(b - a +(a - 2b +c)t). This returns a
    // zero tangent vector when t is 0 or 1, and the control point is equal
    // to the end point. In this case, use the quad end points to compute the tangent.
    if ((tol == 0.0 and src[0].eql(src[1])) or (tol == 1.0 and src[1].eql(src[2]))) {
        return src[2].sub(src[0]);
    }

    const p0 = src[0].toF32x2();
    const p1 = src[1].toF32x2();
    const p2 = src[2].toF32x2();

    const b = p1 - p0;
    const a = p2 - p1 - b;

    const t = a * @as(f32x2, @splat(tol)) + b;
    return Point.fromF32x2(t + t);
}

// Looking for F' dot F'' == 0
//
// A = b - a
// B = c - 2b + a
// C = d - 3c + 3b - a
//
// F' = 3Ct^2 + 6Bt + 3A
// F'' = 6Ct + 6B
//
// F' dot F'' -> CCt^3 + 3BCt^2 + (2BB + CA)t + AB
pub fn findCubicMaxCurvature(src: *const [4]Point, t_values: *[3]f32) []const f32 {
    var coeff_x = formulateF1DotF2(&.{ src[0].x, src[1].x, src[2].x, src[3].x });
    const coeff_y = formulateF1DotF2(&.{ src[0].y, src[1].y, src[2].y, src[3].y });

    for (0..4) |i| {
        coeff_x[i] += coeff_y[i];
    }

    const len = solveCubicPoly(&coeff_x, t_values);
    return t_values[0..len];
}

// Looking for F' dot F'' == 0
//
// A = b - a
// B = c - 2b + a
// C = d - 3c + 3b - a
//
// F' = 3Ct^2 + 6Bt + 3A
// F'' = 6Ct + 6B
//
// F' dot F'' -> CCt^3 + 3BCt^2 + (2BB + CA)t + AB
fn formulateF1DotF2(src: *const [4]f32) [4]f32 {
    const a = src[1] - src[0];
    const b = src[2] - 2.0 * src[1] + src[0];
    const c = src[3] + 3.0 * (src[1] - src[2]) - src[0];

    return .{ c * c, 3.0 * b * c, 2.0 * b * b + c * a, a * b };
}

fn solveCubicPoly(coeff: *const [4]f32, t_values: *[3]f32) usize {
    if (scalar.isNearlyZero(coeff[0])) {
        // We're just a quadratic.
        var tmp_t = newTValues();
        const count = findUnitQuadRoots(coeff[1], coeff[2], coeff[3], &tmp_t);
        for (0..count) |i| {
            t_values[i] = tmp_t[i];
        }
        return count;
    }

    std.debug.assert(coeff[0] != 0.0);
    const inva = scalar.invert(coeff[0]);
    const a = coeff[1] * inva;
    const b = coeff[2] * inva;
    const c = coeff[3] * inva;

    const q = (a * a - b * 3.0) / 9.0;
    const r = (2.0 * a * a * a - 9.0 * a * b + 27.0 * c) / 54.0;

    const q3 = q * q * q;
    const r2_minus_q3 = r * r - q3;
    const adiv3 = a / 3.0;

    if (r2_minus_q3 < 0.0) {
        // We have 3 real roots. The divide/root can, due to finite precisions,
        // be slightly outside of -1...1.
        const theta = std.math.acos(scalar.bound(r / @sqrt(q3), -1.0, 1.0));
        const neg2_root_q = -2.0 * @sqrt(q);

        t_values[0] = scalar.normalizedClamped(neg2_root_q * @cos(theta / 3.0) - adiv3);
        t_values[1] = scalar.normalizedClamped(
            neg2_root_q * @cos((theta + 2.0 * scalar.FLOAT_PI) / 3.0) - adiv3,
        );
        t_values[2] = scalar.normalizedClamped(
            neg2_root_q * @cos((theta - 2.0 * scalar.FLOAT_PI) / 3.0) - adiv3,
        );

        // Now sort the roots.
        sortArray3(t_values);
        return collapseDuplicates3(t_values);
    } else {
        // We have 1 real root.
        var aa = @abs(r) + @sqrt(r2_minus_q3);
        aa = scalarCubeRoot(aa);
        if (r > 0.0) {
            aa = -aa;
        }

        if (aa != 0.0) {
            aa += q / aa;
        }

        t_values[0] = scalar.normalizedClamped(aa - adiv3);
        return 1;
    }
}

fn sortArray3(array: *[3]f32) void {
    if (array[0] > array[1]) {
        std.mem.swap(f32, &array[0], &array[1]);
    }
    if (array[1] > array[2]) {
        std.mem.swap(f32, &array[1], &array[2]);
    }
    if (array[0] > array[1]) {
        std.mem.swap(f32, &array[0], &array[1]);
    }
}

fn collapseDuplicates3(array: *[3]f32) usize {
    var len: usize = 3;
    if (array[1] == array[2]) {
        len = 2;
    }
    if (array[0] == array[1]) {
        len = 1;
    }
    return len;
}

fn scalarCubeRoot(x: f32) f32 {
    return std.math.pow(f32, x, 0.3333333);
}

// This is SkEvalCubicAt split into three functions.
pub fn evalCubicPosAt(src: *const [4]Point, t: f32) Point {
    return Point.fromF32x2(CubicCoeff.fromPoints(src).eval(@splat(t)));
}

// This is SkEvalCubicAt split into three functions.
pub fn evalCubicTangentAt(src: *const [4]Point, t: f32) Point {
    // The derivative equation returns a zero tangent vector when t is 0 or 1,
    // and the adjacent control point is equal to the end point. In this case,
    // use the next control point or the end points to compute the tangent.
    if ((t == 0.0 and src[0].eql(src[1])) or (t == 1.0 and src[2].eql(src[3]))) {
        var tangent = if (t == 0.0) src[2].sub(src[0]) else src[3].sub(src[1]);
        if (tangent.x == 0.0 and tangent.y == 0.0) {
            tangent = src[3].sub(src[0]);
        }
        return tangent;
    } else {
        return evalCubicDerivative(src, t);
    }
}

fn evalCubicDerivative(src: *const [4]Point, t: f32) Point {
    const p0 = src[0].toF32x2();
    const p1 = src[1].toF32x2();
    const p2 = src[2].toF32x2();
    const p3 = src[3].toF32x2();

    const coeff = QuadCoeff{
        .a = p3 + @as(f32x2, @splat(3.0)) * (p1 - p2) - p0,
        .b = times2(p2 - times2(p1) + p0),
        .c = p1 - p0,
    };

    return Point.fromF32x2(coeff.eval(@splat(t)));
}

// Cubic'(t) = At^2 + Bt + C, where
// A = 3(-a + 3(b - c) + d)
// B = 6(a - 2b + c)
// C = 3(b - a)
// Solve for t, keeping only those that fit between 0 < t < 1.
pub fn findCubicExtrema(a: f32, b: f32, c: f32, d: f32, t_values: *[3]f32) usize {
    // We divide A,B,C by 3 to simplify.
    const aa = d - a + 3.0 * (b - c);
    const bb = 2.0 * (a - b - b + c);
    const cc = b - a;

    return findUnitQuadRoots(aa, bb, cc, t_values);
}

// http://www.faculty.idc.ac.il/arik/quality/appendixA.html
//
// Inflection means that curvature is zero.
// Curvature is [F' x F''] / [F'^3]
// So we solve F'x X F''y - F'y X F''y == 0
// After some canceling of the cubic term, we get
// A = b - a
// B = c - 2b + a
// C = d - 3c + 3b - a
// (BxCy - ByCx)t^2 + (AxCy - AyCx)t + AxBy - AyBx == 0
pub fn findCubicInflections(src: *const [4]Point, t_values: *[3]f32) []const f32 {
    const ax = src[1].x - src[0].x;
    const ay = src[1].y - src[0].y;
    const bx = src[2].x - 2.0 * src[1].x + src[0].x;
    const by = src[2].y - 2.0 * src[1].y + src[0].y;
    const cx = src[3].x + 3.0 * (src[1].x - src[2].x) - src[0].x;
    const cy = src[3].y + 3.0 * (src[1].y - src[2].y) - src[0].y;

    const len = findUnitQuadRoots(
        bx * cy - by * cx,
        ax * cy - ay * cx,
        ax * by - ay * bx,
        t_values,
    );

    return t_values[0..len];
}

// Return location (in t) of cubic cusp, if there is one.
// Note that classify cubic code does not reliably return all cusp'd cubics, so
// it is not called here.
pub fn findCubicCusp(src: *const [4]Point) ?f32 {
    // When the adjacent control point matches the end point, it behaves as if
    // the cubic has a cusp: there's a point of max curvature where the derivative
    // goes to zero. Ideally, this would be where t is zero or one, but math
    // error makes not so. It is not uncommon to create cubics this way; skip them.
    if (src[0].eql(src[1])) {
        return null;
    }

    if (src[2].eql(src[3])) {
        return null;
    }

    // Cubics only have a cusp if the line segments formed by the control and end points cross.
    // Detect crossing if line ends are on opposite sides of plane formed by the other line.
    if (onSameSide(src, 0, 2) or onSameSide(src, 2, 0)) {
        return null;
    }

    // Cubics may have multiple points of maximum curvature, although at most only
    // one is a cusp.
    var t_values = [3]f32{ 0.0, 0.0, 0.0 };
    const max_curvature = findCubicMaxCurvature(src, &t_values);
    for (max_curvature) |test_t| {
        if (0.0 >= test_t or test_t >= 1.0) {
            // No need to consider max curvature on the end.
            continue;
        }

        // A cusp is at the max curvature, and also has a derivative close to zero.
        // Choose the 'close to zero' meaning by comparing the derivative length
        // with the overall cubic size.
        const d_pt = evalCubicDerivative(src, test_t);
        const d_pt_magnitude = d_pt.lengthSqd();
        const precision = calcCubicPrecision(src);

        if (d_pt_magnitude < precision) {
            // All three max curvature t values may be close to the cusp;
            // return the first one.
            return scalar.normalizedExclusiveBounded(test_t);
        }
    }

    return null;
}

// Returns true if both points src[testIndex], src[testIndex+1] are in the same half plane defined
// by the line segment src[lineIndex], src[lineIndex+1].
fn onSameSide(src: *const [4]Point, test_index: usize, line_index: usize) bool {
    const origin = src[line_index];
    const line = src[line_index + 1].sub(origin);
    var crosses = [2]f32{ 0.0, 0.0 };
    for (0..2) |index| {
        const test_line = src[test_index + index].sub(origin);
        crosses[index] = line.cross(test_line);
    }
    return crosses[0] * crosses[1] >= 0.0;
}

// Returns a constant proportional to the dimensions of the cubic.
// Constant found through experimentation -- maybe there's a better way....
fn calcCubicPrecision(src: *const [4]Point) f32 {
    return (src[1].distanceToSqd(src[0]) +
        src[2].distanceToSqd(src[1]) +
        src[3].distanceToSqd(src[2])) * 1e-8;
}

pub const Conic = struct {
    points: [3]Point,
    weight: f32,

    pub fn init(pt0: Point, pt1: Point, pt2: Point, weight: f32) Conic {
        return .{ .points = .{ pt0, pt1, pt2 }, .weight = weight };
    }

    pub fn fromPoints(points: []const Point, weight: f32) Conic {
        return .{ .points = .{ points[0], points[1], points[2] }, .weight = weight };
    }

    fn computeQuadPow2(self: Conic, tolerance: f32) ?u8 {
        if (tolerance < 0.0 or !std.math.isFinite(tolerance)) {
            return null;
        }

        if (!self.points[0].isFinite() or !self.points[1].isFinite() or !self.points[2].isFinite()) {
            return null;
        }

        // Limit the number of suggested quads to approximate a conic.
        const MAX_CONIC_TO_QUAD_POW2: usize = 4;

        // "High order approximation of conic sections by quadratic splines"
        // by Michael Floater, 1993.
        const a = self.weight - 1.0;
        const k = a / (4.0 * (2.0 + a));
        const x = k * (self.points[0].x - 2.0 * self.points[1].x + self.points[2].x);
        const y = k * (self.points[0].y - 2.0 * self.points[1].y + self.points[2].y);

        var err_val = @sqrt(x * x + y * y);
        var pow2: u8 = 0;
        for (0..MAX_CONIC_TO_QUAD_POW2) |_| {
            if (err_val <= tolerance) {
                break;
            }
            err_val *= 0.25;
            pow2 += 1;
        }

        // Unlike Skia, we always expect `pow2` to be at least 1.
        // Otherwise it produces ugly results.
        return @max(pow2, 1);
    }

    /// Chops this conic into N quads, stored continuously in `points`, where
    /// N = 1 << pow2. The amount of storage needed is (1 + 2 * N).
    pub fn chopIntoQuadsPow2(self: Conic, pow2: u8, points: []Point) u8 {
        std.debug.assert(pow2 < 5);

        points[0] = self.points[0];
        _ = subdivide(&self, points[1..], pow2);

        const quad_count: usize = @as(usize, 1) << @intCast(pow2);
        const pt_count = 2 * quad_count + 1;

        var any_not_finite = false;
        for (points[0..@min(pt_count, points.len)]) |n| {
            if (!n.isFinite()) {
                any_not_finite = true;
                break;
            }
        }
        if (any_not_finite) {
            // If we generated a non-finite, pin ourselves to the middle of the hull,
            // as our first and last are already on the first/last pts of the hull.
            for (points[1 .. pt_count - 1]) |*p| {
                p.* = self.points[1];
            }
        }

        return @as(u8, 1) << @intCast(pow2);
    }

    fn chop(self: Conic) struct { Conic, Conic } {
        const scale: f32x2 = @splat(1.0 / (1.0 + self.weight));
        const new_w = subdivideWeightValue(self.weight);

        const p0 = self.points[0].toF32x2();
        const p1 = self.points[1].toF32x2();
        const p2 = self.points[2].toF32x2();
        const ww: f32x2 = @splat(self.weight);

        const wp1 = ww * p1;
        const m = (p0 + times2(wp1) + p2) * scale * @as(f32x2, @splat(0.5));
        var m_pt = Point.fromF32x2(m);
        if (!m_pt.isFinite()) {
            const w_d: f64 = self.weight;
            const w_2 = w_d * 2.0;
            const scale_half = 1.0 / (1.0 + w_d) * 0.5;
            m_pt.x = @floatCast((@as(f64, self.points[0].x) +
                w_2 * @as(f64, self.points[1].x) +
                @as(f64, self.points[2].x)) * scale_half);
            m_pt.y = @floatCast((@as(f64, self.points[0].y) +
                w_2 * @as(f64, self.points[1].y) +
                @as(f64, self.points[2].y)) * scale_half);
        }

        return .{
            Conic{
                .points = .{ self.points[0], Point.fromF32x2((p0 + wp1) * scale), m_pt },
                .weight = new_w,
            },
            Conic{
                .points = .{ m_pt, Point.fromF32x2((wp1 + p2) * scale), self.points[2] },
                .weight = new_w,
            },
        };
    }

    pub fn buildUnitArc(
        u_start: Point,
        u_stop: Point,
        dir: PathDirection,
        user_transform: Transform,
        dst: *[5]Conic,
    ) ?[]const Conic {
        // Rotate by x,y so that u_start is (1.0).
        const x = u_start.dot(u_stop);
        var y = u_start.cross(u_stop);

        const abs_y = @abs(y);

        // Check for (effectively) coincident vectors. This can happen if our angle
        // is nearly 0 or nearly 180 (y == 0). We use the dot-prod to distinguish
        // between 0 and 180 (x > 0).
        if (abs_y <= scalar.SCALAR_NEARLY_ZERO and
            x > 0.0 and
            ((y >= 0.0 and dir == .cw) or (y <= 0.0 and dir == .ccw)))
        {
            return null;
        }

        if (dir == .ccw) {
            y = -y;
        }

        // We decide to use 1-conic per quadrant of a circle. What quadrant does [xy] lie in?
        //      0 == [0  .. 90)
        //      1 == [90 ..180)
        //      2 == [180..270)
        //      3 == [270..360)
        //
        var quadrant: usize = 0;
        if (y == 0.0) {
            quadrant = 2; // 180
            std.debug.assert((x + 1.0) <= scalar.SCALAR_NEARLY_ZERO);
        } else if (x == 0.0) {
            std.debug.assert(abs_y - 1.0 <= scalar.SCALAR_NEARLY_ZERO);
            quadrant = if (y > 0.0) 1 else 3; // 90 / 270
        } else {
            if (y < 0.0) {
                quadrant += 2;
            }
            if ((x < 0.0) != (y < 0.0)) {
                quadrant += 1;
            }
        }

        const quadrant_points = [8]Point{
            Point.fromXy(1.0, 0.0),
            Point.fromXy(1.0, 1.0),
            Point.fromXy(0.0, 1.0),
            Point.fromXy(-1.0, 1.0),
            Point.fromXy(-1.0, 0.0),
            Point.fromXy(-1.0, -1.0),
            Point.fromXy(0.0, -1.0),
            Point.fromXy(1.0, -1.0),
        };

        const QUADRANT_WEIGHT: f32 = scalar.SCALAR_ROOT_2_OVER_2;

        var conic_count = quadrant;
        for (0..conic_count) |i| {
            dst[i] = Conic.fromPoints(quadrant_points[i * 2 ..], QUADRANT_WEIGHT);
        }

        // Now compute any remaining (sub-90-degree) arc for the last conic.
        const final_pt = Point.fromXy(x, y);
        const last_q = quadrant_points[quadrant * 2]; // Will already be a unit-vector.
        const dot = last_q.dot(final_pt);
        std.debug.assert(0.0 <= dot and dot <= 1.0 + scalar.SCALAR_NEARLY_ZERO);

        if (dot < 1.0) {
            var off_curve = Point.fromXy(last_q.x + x, last_q.y + y);

            // Compute the bisector vector, and then rescale to be the off-curve point.
            // We compute its length from cos(theta/2) = length / 1, using half-angle identity we get
            // length = sqrt(2 / (1 + cos(theta)). We already have cos() when to computed the dot.
            // This is nice, since our computed weight is cos(theta/2) as well!
            const cos_theta_over_2 = @sqrt((1.0 + dot) / 2.0);
            _ = off_curve.setLength(scalar.invert(cos_theta_over_2));
            if (!last_q.almostEqual(off_curve)) {
                dst[conic_count] = Conic.init(last_q, off_curve, final_pt, cos_theta_over_2);
                conic_count += 1;
            }
        }

        // Now handle counter-clockwise and the initial unitStart rotation.
        var transform = Transform.fromSinCos(u_start.y, u_start.x);
        if (dir == .ccw) {
            transform = transform.preScale(1.0, -1.0);
        }
        transform = transform.postConcat(user_transform);

        for (dst[0..conic_count]) |*conic| {
            transform.mapPoints(&conic.points);
        }

        if (conic_count == 0) {
            return null;
        } else {
            return dst[0..conic_count];
        }
    }
};

fn subdivideWeightValue(w: f32) f32 {
    return @sqrt(0.5 + w * 0.5);
}

fn subdivide(src: *const Conic, points_in: []Point, level_in: u8) []Point {
    var points = points_in;
    var level = level_in;

    if (level == 0) {
        points[0] = src.points[1];
        points[1] = src.points[2];
        return points[2..];
    } else {
        var dst = src.chop();
        const start_y = src.points[0].y;
        const end_y = src.points[2].y;

        if (between(start_y, src.points[1].y, end_y)) {
            // If the input is monotonic and the output is not, the scan converter hangs.
            // Ensure that the chopped conics maintain their y-order.
            const mid_y = dst[0].points[2].y;
            if (!between(start_y, mid_y, end_y)) {
                // If the computed midpoint is outside the ends, move it to the closer one.
                const closer_y = if (@abs(mid_y - start_y) < @abs(mid_y - end_y)) start_y else end_y;
                dst[0].points[2].y = closer_y;
                dst[1].points[0].y = closer_y;
            }

            if (!between(start_y, dst[0].points[1].y, dst[0].points[2].y)) {
                // If the 1st control is not between the start and end, put it at the start.
                // This also reduces the quad to a line.
                dst[0].points[1].y = start_y;
            }

            if (!between(dst[1].points[0].y, dst[1].points[1].y, end_y)) {
                // If the 2nd control is not between the start and end, put it at the end.
                // This also reduces the quad to a line.
                dst[1].points[1].y = end_y;
            }

            // Verify that all five points are in order.
            std.debug.assert(between(start_y, dst[0].points[1].y, dst[0].points[2].y));
            std.debug.assert(between(dst[0].points[1].y, dst[0].points[2].y, dst[1].points[1].y));
            std.debug.assert(between(dst[0].points[2].y, dst[1].points[1].y, end_y));
        }

        level -= 1;
        points = subdivide(&dst[0], points, level);
        return subdivide(&dst[1], points, level);
    }
}

// This was originally developed and tested for pathops: see SkOpTypes.h.
// Returns true if (a <= b <= c) || (a >= b >= c).
fn between(a: f32, b: f32, c: f32) bool {
    return (a - b) * (c - b) <= 0.0;
}

pub const AutoConicToQuads = struct {
    points: [64]Point,
    /// The number of quads.
    len: u8,

    pub fn compute(pt0: Point, pt1: Point, pt2: Point, weight: f32) ?AutoConicToQuads {
        const conic = Conic.init(pt0, pt1, pt2, weight);
        const pow2 = conic.computeQuadPow2(0.25) orelse return null;
        var points = std.mem.zeroes([64]Point);
        const len = conic.chopIntoQuadsPow2(pow2, &points);
        return .{ .points = points, .len = len };
    }
};

test "eval cubic at 0" {
    const src = [4]Point{
        Point.fromXy(30.0, 40.0),
        Point.fromXy(30.0, 40.0),
        Point.fromXy(171.0, 45.0),
        Point.fromXy(180.0, 155.0),
    };
    try std.testing.expect(evalCubicPosAt(&src, 0.0).eql(Point.fromXy(30.0, 40.0)));
    try std.testing.expect(evalCubicTangentAt(&src, 0.0).eql(Point.fromXy(141.0, 5.0)));
}

test "find cubic max curvature" {
    const src = [4]Point{
        Point.fromXy(20.0, 160.0),
        Point.fromXy(20.0001, 160.0),
        Point.fromXy(160.0, 20.0),
        Point.fromXy(160.0001, 20.0),
    };
    var t_values = [3]f32{ 0.0, 0.0, 0.0 };
    const found = findCubicMaxCurvature(&src, &t_values);
    try std.testing.expectEqualSlices(f32, &.{ 0.0, 0.5, 1.0 }, found);
}
