//! Port of tiny-skia/src/path64/quad64.rs.

const std = @import("std");
const mod = @import("mod.zig");

pub fn pushValidTs(s: []const f64, real_roots: usize, t: []f64) usize {
    var found_roots: usize = 0;
    outer: for (0..real_roots) |index| {
        var t_value = s[index];
        if (mod.approximatelyZeroOrMore(t_value) and mod.approximatelyOneOrLess(t_value)) {
            t_value = mod.bound(t_value, 0.0, 1.0);

            for (0..found_roots) |idx2| {
                if (mod.approximatelyEqual(t[idx2], t_value)) {
                    continue :outer;
                }
            }

            t[found_roots] = t_value;
            found_roots += 1;
        }
    }

    return found_roots;
}

pub fn rootsValidT(a: f64, b: f64, c: f64, t: []f64) usize {
    var s: [3]f64 = .{ 0.0, 0.0, 0.0 };
    const real_roots = rootsReal(a, b, c, &s);
    return pushValidTs(&s, real_roots, t);
}

pub fn rootsReal(a: f64, b: f64, c: f64, s: *[3]f64) usize {
    if (a == 0.0) {
        return handleZero(b, c, s);
    }

    const p = b / (2.0 * a);
    const q = c / a;
    if (mod.approximatelyZero(a) and (mod.approximatelyZeroInverse(p) or mod.approximatelyZeroInverse(q))) {
        return handleZero(b, c, s);
    }

    // normal form: x^2 + px + q = 0
    const p2 = p * p;
    if (!mod.almostDequalUlps(p2, q) and p2 < q) {
        return 0;
    }

    var sqrt_d: f64 = 0.0;
    if (p2 > q) {
        sqrt_d = @sqrt(p2 - q);
    }

    s[0] = sqrt_d - p;
    s[1] = -sqrt_d - p;
    return @as(usize, 1) + @intFromBool(!mod.almostDequalUlps(s[0], s[1]));
}

fn handleZero(b: f64, c: f64, s: *[3]f64) usize {
    if (mod.approximatelyZero(b)) {
        s[0] = 0.0;
        return @intFromBool(c == 0.0);
    } else {
        s[0] = -c / b;
        return 1;
    }
}

test "rootsValidT" {
    var t: [3]f64 = undefined;
    // x^2 - 1 = 0 has roots at -1 and 1; only 1 is in 0..=1.
    const n = rootsValidT(1.0, 0.0, -1.0, &t);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), t[0], 1e-12);
}
