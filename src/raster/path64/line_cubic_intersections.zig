//! Port of tiny-skia/src/path64/line_cubic_intersections.rs. Finds the t
//! values where a cubic crosses a horizontal or vertical line. The derivation
//! in the Rust comments is kept in the Rust source; the maths is the same.

const std = @import("std");
const cubic64 = @import("cubic64.zig");
const Cubic64 = cubic64.Cubic64;
const point64 = @import("point64.zig");
const SearchAxis = point64.SearchAxis;
const mod = @import("mod.zig");

pub fn horizontalIntersect(cubic: *const Cubic64, axis_intercept: f64, roots: *[3]f64) usize {
    const src = cubic.asF64Slice();
    const coef = cubic64.coefficients(src[1..]);
    const a = coef[0];
    const b = coef[1];
    const c = coef[2];
    var d = coef[3];
    d -= axis_intercept;
    var count = cubic64.rootsValidT(a, b, c, d, roots);
    var index: usize = 0;
    while (index < count) {
        const calc_pt = cubic.pointAtT(roots[index]);
        if (!mod.approximatelyEqual(calc_pt.y, axis_intercept)) {
            var extreme_ts: [6]f64 = .{ 0.0, 0.0, 0.0, 0.0, 0.0, 0.0 };
            const extrema = cubic64.findExtrema(src[1..], &extreme_ts);
            count = cubic.searchRoots(
                extrema,
                axis_intercept,
                SearchAxis.y,
                &extreme_ts,
                roots,
            );
            break;
        }

        index += 1;
    }

    return count;
}

pub fn verticalIntersect(cubic: *const Cubic64, axis_intercept: f64, roots: *[3]f64) usize {
    const src = cubic.asF64Slice();
    const coef = cubic64.coefficients(&src);
    const a = coef[0];
    const b = coef[1];
    const c = coef[2];
    var d = coef[3];
    d -= axis_intercept;
    var count = cubic64.rootsValidT(a, b, c, d, roots);
    var index: usize = 0;
    while (index < count) {
        const calc_pt = cubic.pointAtT(roots[index]);
        if (!mod.approximatelyEqual(calc_pt.x, axis_intercept)) {
            var extreme_ts: [6]f64 = .{ 0.0, 0.0, 0.0, 0.0, 0.0, 0.0 };
            const extrema = cubic64.findExtrema(&src, &extreme_ts);
            count = cubic.searchRoots(
                extrema,
                axis_intercept,
                SearchAxis.x,
                &extreme_ts,
                roots,
            );
            break;
        }

        index += 1;
    }

    return count;
}
