//! Port of tiny-skia/src/path64/cubic64.rs.

const std = @import("std");
const point64 = @import("point64.zig");
const Point64 = point64.Point64;
const SearchAxis = point64.SearchAxis;
const quad64 = @import("quad64.zig");
const mod = @import("mod.zig");

pub const POINT_COUNT: usize = 4;
const PI: f64 = 3.141592653589793;

pub const Cubic64Pair = struct {
    points: [7]Point64,
};

pub const Cubic64 = struct {
    points: [POINT_COUNT]Point64,

    pub fn init(points: [POINT_COUNT]Point64) Cubic64 {
        return Cubic64{ .points = points };
    }

    pub fn asF64Slice(self: *const Cubic64) [POINT_COUNT * 2]f64 {
        return .{
            self.points[0].x,
            self.points[0].y,
            self.points[1].x,
            self.points[1].y,
            self.points[2].x,
            self.points[2].y,
            self.points[3].x,
            self.points[3].y,
        };
    }

    pub fn pointAtT(self: *const Cubic64, t: f64) Point64 {
        if (t == 0.0) {
            return self.points[0];
        }

        if (t == 1.0) {
            return self.points[3];
        }

        const one_t = 1.0 - t;
        const one_t2 = one_t * one_t;
        const a = one_t2 * one_t;
        const b = 3.0 * one_t2 * t;
        const t2 = t * t;
        const c = 3.0 * one_t * t2;
        const d = t2 * t;
        return Point64.fromXy(
            a * self.points[0].x +
                b * self.points[1].x +
                c * self.points[2].x +
                d * self.points[3].x,
            a * self.points[0].y +
                b * self.points[1].y +
                c * self.points[2].y +
                d * self.points[3].y,
        );
    }

    pub fn searchRoots(
        self: *const Cubic64,
        extrema_in: usize,
        axis_intercept: f64,
        x_axis: SearchAxis,
        extreme_ts: *[6]f64,
        valid_roots: []f64,
    ) usize {
        var extrema = extrema_in;
        extrema += self.findInflections(extreme_ts[extrema..]);
        extreme_ts[extrema] = 0.0;
        extrema += 1;
        extreme_ts[extrema] = 1.0;
        std.debug.assert(extrema < 6);
        insertionSortF64(extreme_ts[0..extrema]);
        var valid_count: usize = 0;
        var index: usize = 0;
        while (index < extrema) {
            const min = extreme_ts[index];
            index += 1;
            const max = extreme_ts[index];
            if (min == max) {
                continue;
            }

            const new_t = self.binarySearch(min, max, axis_intercept, x_axis);
            if (new_t >= 0.0) {
                if (valid_count >= 3) {
                    return 0;
                }

                valid_roots[valid_count] = new_t;
                valid_count += 1;
            }
        }

        return valid_count;
    }

    fn findInflections(self: *const Cubic64, t_values: []f64) usize {
        const ax = self.points[1].x - self.points[0].x;
        const ay = self.points[1].y - self.points[0].y;
        const bx = self.points[2].x - 2.0 * self.points[1].x + self.points[0].x;
        const by = self.points[2].y - 2.0 * self.points[1].y + self.points[0].y;
        const cx = self.points[3].x + 3.0 * (self.points[1].x - self.points[2].x) - self.points[0].x;
        const cy = self.points[3].y + 3.0 * (self.points[1].y - self.points[2].y) - self.points[0].y;
        return quad64.rootsValidT(
            bx * cy - by * cx,
            ax * cy - ay * cx,
            ax * by - ay * bx,
            t_values,
        );
    }

    // give up when changing t no longer moves point
    // also, copy point rather than recompute it when it does change
    fn binarySearch(self: *const Cubic64, min: f64, max: f64, axis_intercept: f64, x_axis: SearchAxis) f64 {
        var t = (min + max) / 2.0;
        var step = (t - min) / 2.0;
        var cubic_at_t = self.pointAtT(t);
        var calc_pos = cubic_at_t.axisCoord(x_axis);
        var calc_dist = calc_pos - axis_intercept;
        while (true) {
            const prior_t = @max(min, t - step);
            const less_pt = self.pointAtT(prior_t);
            if (mod.approximatelyEqualHalf(less_pt.x, cubic_at_t.x) and
                mod.approximatelyEqualHalf(less_pt.y, cubic_at_t.y))
            {
                return -1.0; // binary search found no point at this axis intercept
            }

            const less_dist = less_pt.axisCoord(x_axis) - axis_intercept;
            const last_step = step;
            step /= 2.0;
            const ok_less = if (calc_dist > 0.0)
                calc_dist > less_dist
            else
                calc_dist < less_dist;
            if (ok_less) {
                t = prior_t;
            } else {
                const next_t = t + last_step;
                if (next_t > max) {
                    return -1.0;
                }

                const more_pt = self.pointAtT(next_t);
                if (mod.approximatelyEqualHalf(more_pt.x, cubic_at_t.x) and
                    mod.approximatelyEqualHalf(more_pt.y, cubic_at_t.y))
                {
                    return -1.0; // binary search found no point at this axis intercept
                }

                const more_dist = more_pt.axisCoord(x_axis) - axis_intercept;
                const ok_more = if (calc_dist > 0.0)
                    calc_dist <= more_dist
                else
                    calc_dist >= more_dist;
                if (ok_more) {
                    continue;
                }

                t = next_t;
            }

            const test_at_t = self.pointAtT(t);
            cubic_at_t = test_at_t;
            calc_pos = cubic_at_t.axisCoord(x_axis);
            calc_dist = calc_pos - axis_intercept;

            if (mod.approximatelyEqual(calc_pos, axis_intercept)) {
                break;
            }
        }

        return t;
    }

    pub fn chopAt(self: *const Cubic64, t: f64) Cubic64Pair {
        var dst: [7]Point64 = @splat(Point64.zero);
        if (t == 0.5) {
            dst[0] = self.points[0];
            dst[1].x = (self.points[0].x + self.points[1].x) / 2.0;
            dst[1].y = (self.points[0].y + self.points[1].y) / 2.0;
            dst[2].x = (self.points[0].x + 2.0 * self.points[1].x + self.points[2].x) / 4.0;
            dst[2].y = (self.points[0].y + 2.0 * self.points[1].y + self.points[2].y) / 4.0;
            dst[3].x =
                (self.points[0].x + 3.0 * (self.points[1].x + self.points[2].x) + self.points[3].x) /
                8.0;
            dst[3].y =
                (self.points[0].y + 3.0 * (self.points[1].y + self.points[2].y) + self.points[3].y) /
                8.0;
            dst[4].x = (self.points[1].x + 2.0 * self.points[2].x + self.points[3].x) / 4.0;
            dst[4].y = (self.points[1].y + 2.0 * self.points[2].y + self.points[3].y) / 4.0;
            dst[5].x = (self.points[2].x + self.points[3].x) / 2.0;
            dst[5].y = (self.points[2].y + self.points[3].y) / 2.0;
            dst[6] = self.points[3];

            return Cubic64Pair{ .points = dst };
        } else {
            interpCubicCoordsX(&self.points, t, &dst);
            interpCubicCoordsY(&self.points, t, &dst);
            return Cubic64Pair{ .points = dst };
        }
    }
};

/// Stable insertion sort with Rust's `cmp_f64` order (NaN compares Equal).
/// Rust's `sort_by` is stable; this keeps equal elements in order too.
fn insertionSortF64(items: []f64) void {
    var i: usize = 1;
    while (i < items.len) : (i += 1) {
        var j = i;
        while (j > 0 and cmpF64Greater(items[j - 1], items[j])) : (j -= 1) {
            const tmp = items[j - 1];
            items[j - 1] = items[j];
            items[j] = tmp;
        }
    }
}

fn cmpF64Greater(a: f64, b: f64) bool {
    return a > b;
}

pub fn coefficients(src: []const f64) struct { f64, f64, f64, f64 } {
    var a = src[6]; // d
    var b = src[4] * 3.0; // 3*c
    var c = src[2] * 3.0; // 3*b
    const d = src[0]; // a
    a -= d - c + b; // A =   -a + 3*b - 3*c + d
    b += 3.0 * d - 2.0 * c; // B =  3*a - 6*b + 3*c
    c -= 3.0 * d; // C = -3*a + 3*b

    return .{ a, b, c, d };
}

pub fn rootsValidT(a: f64, b: f64, c: f64, d: f64, t: *[3]f64) usize {
    var s: [3]f64 = .{ 0.0, 0.0, 0.0 };
    const real_roots = rootsReal(a, b, c, d, &s);
    var found_roots = quad64.pushValidTs(&s, real_roots, t);
    outer: for (0..real_roots) |index| {
        const t_value = s[index];
        if (!mod.approximatelyOneOrLess(t_value) and mod.between(t_value, 1.0, 1.00005)) {
            for (0..found_roots) |idx2| {
                if (mod.approximatelyEqual(t[idx2], 1.0)) {
                    continue :outer;
                }
            }

            std.debug.assert(found_roots < 3);
            t[found_roots] = 1.0;
            found_roots += 1;
        } else if (!mod.approximatelyZeroOrMore(t_value) and mod.between(t_value, -0.00005, 0.0)) {
            for (0..found_roots) |idx2| {
                if (mod.approximatelyEqual(t[idx2], 0.0)) {
                    continue :outer;
                }
            }

            std.debug.assert(found_roots < 3);
            t[found_roots] = 0.0;
            found_roots += 1;
        }
    }

    return found_roots;
}

fn rootsReal(a: f64, b: f64, c: f64, d: f64, s: *[3]f64) usize {
    if (mod.approximatelyZero(a) and
        mod.approximatelyZeroWhenComparedTo(a, b) and
        mod.approximatelyZeroWhenComparedTo(a, c) and
        mod.approximatelyZeroWhenComparedTo(a, d))
    {
        // we're just a quadratic
        return quad64.rootsReal(b, c, d, s);
    }

    if (mod.approximatelyZeroWhenComparedTo(d, a) and
        mod.approximatelyZeroWhenComparedTo(d, b) and
        mod.approximatelyZeroWhenComparedTo(d, c))
    {
        // 0 is one root
        var num = quad64.rootsReal(a, b, c, s);
        for (0..num) |i| {
            if (mod.approximatelyZero(s[i])) {
                return num;
            }
        }

        s[num] = 0.0;
        num += 1;

        return num;
    }

    if (mod.approximatelyZero(a + b + c + d)) {
        // 1 is one root
        var num = quad64.rootsReal(a, a + b, -d, s);
        for (0..num) |i| {
            if (mod.almostDequalUlps(s[i], 1.0)) {
                return num;
            }
        }
        s[num] = 1.0;
        num += 1;
        return num;
    }

    const inv_a = 1.0 / a;
    const na = b * inv_a;
    const nb = c * inv_a;
    const nc = d * inv_a;

    const a2 = na * na;
    const q = (a2 - nb * 3.0) / 9.0;
    const r = (2.0 * a2 * na - 9.0 * na * nb + 27.0 * nc) / 54.0;
    const r2 = r * r;
    const q3 = q * q * q;
    const r2_minus_q3 = r2 - q3;
    const adiv3 = na / 3.0;
    var offset: usize = 0;
    if (r2_minus_q3 < 0.0) {
        // we have 3 real roots

        // the divide/root can, due to finite precisions, be slightly outside of -1...1
        const theta = mod.bound(r / @sqrt(q3), -1.0, 1.0);
        const theta_acos = std.math.acos(theta);
        const neg2_root_q = -2.0 * @sqrt(q);

        var rr = neg2_root_q * @cos(theta_acos / 3.0) - adiv3;
        s[offset] = rr;
        offset += 1;

        rr = neg2_root_q * @cos((theta_acos + 2.0 * PI) / 3.0) - adiv3;
        if (!mod.almostDequalUlps(s[0], rr)) {
            s[offset] = rr;
            offset += 1;
        }

        rr = neg2_root_q * @cos((theta_acos - 2.0 * PI) / 3.0) - adiv3;
        if (!mod.almostDequalUlps(s[0], rr) and (offset == 1 or !mod.almostDequalUlps(s[1], rr))) {
            s[offset] = rr;
            offset += 1;
        }
    } else {
        // we have 1 real root
        const sqrt_r2_minus_q3 = @sqrt(r2_minus_q3);
        var aa = @abs(r) + sqrt_r2_minus_q3;
        aa = mod.cubeRoot(aa);
        if (r > 0.0) {
            aa = -aa;
        }

        if (aa != 0.0) {
            aa += q / aa;
        }

        var rr2 = aa - adiv3;
        s[offset] = rr2;
        offset += 1;
        if (mod.almostDequalUlps(rr2, q3)) {
            rr2 = -aa / 2.0 - adiv3;
            if (!mod.almostDequalUlps(s[0], rr2)) {
                s[offset] = rr2;
                offset += 1;
            }
        }
    }

    return offset;
}

pub fn findExtrema(src: []const f64, t_values: []f64) usize {
    // we divide A,B,C by 3 to simplify
    const a = src[0];
    const b = src[2];
    const c = src[4];
    const d = src[6];
    const a2 = d - a + 3.0 * (b - c);
    const b2 = 2.0 * (a - b - b + c);
    const c2 = b - a;

    return quad64.rootsValidT(a2, b2, c2, t_values);
}

fn interpCubicCoordsX(src: *const [4]Point64, t: f64, dst: *[7]Point64) void {
    const ab = mod.interp(src[0].x, src[1].x, t);
    const bc = mod.interp(src[1].x, src[2].x, t);
    const cd = mod.interp(src[2].x, src[3].x, t);
    const abc = mod.interp(ab, bc, t);
    const bcd = mod.interp(bc, cd, t);
    const abcd = mod.interp(abc, bcd, t);

    dst[0].x = src[0].x;
    dst[1].x = ab;
    dst[2].x = abc;
    dst[3].x = abcd;
    dst[4].x = bcd;
    dst[5].x = cd;
    dst[6].x = src[3].x;
}

fn interpCubicCoordsY(src: *const [4]Point64, t: f64, dst: *[7]Point64) void {
    const ab = mod.interp(src[0].y, src[1].y, t);
    const bc = mod.interp(src[1].y, src[2].y, t);
    const cd = mod.interp(src[2].y, src[3].y, t);
    const abc = mod.interp(ab, bc, t);
    const bcd = mod.interp(bc, cd, t);
    const abcd = mod.interp(abc, bcd, t);

    dst[0].y = src[0].y;
    dst[1].y = ab;
    dst[2].y = abc;
    dst[3].y = abcd;
    dst[4].y = bcd;
    dst[5].y = cd;
    dst[6].y = src[3].y;
}
