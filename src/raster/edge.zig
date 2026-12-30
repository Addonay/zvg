//! Port of tiny-skia/src/edge.rs. An edge is one line, quadratic or cubic
//! piece of a path, in fixed point, stepped one scanline at a time.
//!
//! Rust's `Deref` to `LineEdge` is `asLine()` / `asLineMut()` here.

const std = @import("std");
const path = @import("../path/root.zig");
const Point = path.Point;

const fixed = @import("fixed_point.zig");
const FDot16 = fixed.FDot16;
const FDot6 = fixed.FDot6;
const fdot6 = fixed.fdot6;
const fdot16 = fixed.fdot16;
const math = @import("math.zig");

/// We store 1<<shift in a (signed) byte, so its maximum value is 1<<6 == 64.
///
/// Note that this limits the number of lines we use to approximate a curve.
/// If we need to increase this, we need to store curve_count in something
/// larger than i8.
const MAX_COEFF_SHIFT: i32 = 6;

pub const Edge = union(enum) {
    line: LineEdge,
    quadratic: QuadraticEdge,
    cubic: CubicEdge,

    pub fn asLine(self: *const Edge) *const LineEdge {
        return switch (self.*) {
            .line => |*line| line,
            .quadratic => |*quad| &quad.line,
            .cubic => |*cubic| &cubic.line,
        };
    }

    pub fn asLineMut(self: *Edge) *LineEdge {
        return switch (self.*) {
            .line => |*line| line,
            .quadratic => |*quad| &quad.line,
            .cubic => |*cubic| &cubic.line,
        };
    }
};

pub const LineEdge = struct {
    // Imitate a linked list.
    prev: ?u32 = null,
    next: ?u32 = null,

    x: FDot16 = 0,
    dx: FDot16 = 0,
    first_y: i32 = 0,
    last_y: i32 = 0,
    winding: i8 = 0, // 1 or -1

    pub fn init(p0: Point, p1: Point, shift: i32) ?LineEdge {
        const scale: f32 = @floatFromInt(@as(i32, 1) << @intCast(shift + 6));
        var x0 = std.math.lossyCast(i32, p0.x * scale);
        var y0 = std.math.lossyCast(i32, p0.y * scale);
        var x1 = std.math.lossyCast(i32, p1.x * scale);
        var y1 = std.math.lossyCast(i32, p1.y * scale);

        var winding: i8 = 1;

        if (y0 > y1) {
            std.mem.swap(i32, &x0, &x1);
            std.mem.swap(i32, &y0, &y1);
            winding = -1;
        }

        const top = fdot6.round(y0);
        const bottom = fdot6.round(y1);

        // are we a zero-height line?
        if (top == bottom) {
            return null;
        }

        const slope = fdot6.div(x1 - x0, y1 - y0);
        const dy = computeDy(top, y0);

        return LineEdge{
            .next = null,
            .prev = null,
            .x = fdot6.toFdot16(x0 + fdot16.mul(slope, dy)),
            .dx = slope,
            .first_y = top,
            .last_y = bottom - 1,
            .winding = winding,
        };
    }

    pub fn isVertical(self: *const LineEdge) bool {
        return self.dx == 0;
    }

    fn update(self: *LineEdge, x0_in: FDot16, y0_in: FDot16, x1_in: FDot16, y1_in: FDot16) bool {
        std.debug.assert(self.winding == 1 or self.winding == -1);

        const y0 = y0_in >> 10;
        const y1 = y1_in >> 10;

        std.debug.assert(y0 <= y1);

        const top = fdot6.round(y0);
        const bottom = fdot6.round(y1);

        // are we a zero-height line?
        if (top == bottom) {
            return false;
        }

        const x0 = x0_in >> 10;
        const x1 = x1_in >> 10;

        const slope = fdot6.div(x1 - x0, y1 - y0);
        const dy = computeDy(top, y0);

        self.x = fdot6.toFdot16(x0 + fdot16.mul(slope, dy));
        self.dx = slope;
        self.first_y = top;
        self.last_y = bottom - 1;

        return true;
    }
};

pub const QuadraticEdge = struct {
    line: LineEdge,
    curve_count: i8,
    curve_shift: u8, // applied to all dx/ddx/dddx
    qx: FDot16,
    qy: FDot16,
    qdx: FDot16,
    qdy: FDot16,
    qddx: FDot16,
    qddy: FDot16,
    q_last_x: FDot16,
    q_last_y: FDot16,

    pub fn init(points: []const Point, shift: i32) ?QuadraticEdge {
        var quad = QuadraticEdge.new2(points, shift) orelse return null;
        if (quad.update()) {
            return quad;
        } else {
            return null;
        }
    }

    fn new2(points: []const Point, shift_in: i32) ?QuadraticEdge {
        var shift = shift_in;
        const scale: f32 = @floatFromInt(@as(i32, 1) << @intCast(shift + 6));
        var x0 = std.math.lossyCast(i32, points[0].x * scale);
        var y0 = std.math.lossyCast(i32, points[0].y * scale);
        const x1 = std.math.lossyCast(i32, points[1].x * scale);
        const y1 = std.math.lossyCast(i32, points[1].y * scale);
        var x2 = std.math.lossyCast(i32, points[2].x * scale);
        var y2 = std.math.lossyCast(i32, points[2].y * scale);

        var winding: i8 = 1;
        if (y0 > y2) {
            std.mem.swap(i32, &x0, &x2);
            std.mem.swap(i32, &y0, &y2);
            winding = -1;
        }
        std.debug.assert(y0 <= y1 and y1 <= y2);

        const top = fdot6.round(y0);
        const bottom = fdot6.round(y2);

        // are we a zero-height quad (line)?
        if (top == bottom) {
            return null;
        }

        // compute number of steps needed (1 << shift)
        {
            const dx = (math.leftShift(x1, 1) - x0 - x2) >> 2;
            const dy = (math.leftShift(y1, 1) - y0 - y2) >> 2;
            // This is a little confusing:
            // before this line, shift is the scale up factor for AA;
            // after this line, shift is the fCurveShift.
            shift = diffToShift(dx, dy, shift);
            std.debug.assert(shift >= 0);
        }

        // need at least 1 subdivision for our bias trick
        if (shift == 0) {
            shift = 1;
        } else if (shift > MAX_COEFF_SHIFT) {
            shift = MAX_COEFF_SHIFT;
        }

        const curve_count: i8 = math.wrapCast(i8, @as(i32, 1) << @intCast(shift));

        // We want to reformulate into polynomial form, to make it clear how we
        // should forward-difference.
        //
        // p0 (1 - t)^2 + p1 t(1 - t) + p2 t^2 ==> At^2 + Bt + C
        //
        // A = p0 - 2p1 + p2
        // B = 2(p1 - p0)
        // C = p0
        //
        // Our caller must have constrained our inputs (p0..p2) to all fit into
        // 16.16. However, as seen above, we sometimes compute values that can be
        // larger (e.g. B = 2*(p1 - p0)). To guard against overflow, we will store
        // A and B at 1/2 of their actual value, and just apply a 2x scale during
        // application in updateQuadratic(). Hence we store (shift - 1) in
        // curve_shift.

        const curve_shift: u8 = math.wrapCast(u8, shift - 1);

        var a = fdot6ToFixedDiv2(x0 - x1 - x1 + x2); // 1/2 the real value
        var b = fdot6.toFdot16(x1 - x0); // 1/2 the real value

        const qx = fdot6.toFdot16(x0);
        const qdx = b + (a >> @intCast(shift)); // biased by shift
        const qddx = a >> @intCast(shift - 1); // biased by shift

        a = fdot6ToFixedDiv2(y0 - y1 - y1 + y2); // 1/2 the real value
        b = fdot6.toFdot16(y1 - y0); // 1/2 the real value

        const qy = fdot6.toFdot16(y0);
        const qdy = b + (a >> @intCast(shift)); // biased by shift
        const qddy = a >> @intCast(shift - 1); // biased by shift

        const q_last_x = fdot6.toFdot16(x2);
        const q_last_y = fdot6.toFdot16(y2);

        return QuadraticEdge{
            .line = LineEdge{
                .next = null,
                .prev = null,
                .x = 0,
                .dx = 0,
                .first_y = 0,
                .last_y = 0,
                .winding = winding,
            },
            .curve_count = curve_count,
            .curve_shift = curve_shift,
            .qx = qx,
            .qy = qy,
            .qdx = qdx,
            .qdy = qdy,
            .qddx = qddx,
            .qddy = qddy,
            .q_last_x = q_last_x,
            .q_last_y = q_last_y,
        };
    }

    pub fn update(self: *QuadraticEdge) bool {
        var success: bool = undefined;
        var count = self.curve_count;
        var oldx = self.qx;
        var oldy = self.qy;
        var dx = self.qdx;
        var dy = self.qdy;
        var newx: FDot16 = undefined;
        var newy: FDot16 = undefined;
        const shift = self.curve_shift;

        std.debug.assert(count > 0);

        while (true) {
            count -= 1;
            if (count > 0) {
                newx = oldx + (dx >> @intCast(shift));
                dx += self.qddx;
                newy = oldy + (dy >> @intCast(shift));
                dy += self.qddy;
            } else {
                // last segment
                newx = self.q_last_x;
                newy = self.q_last_y;
            }
            success = self.line.update(oldx, oldy, newx, newy);
            oldx = newx;
            oldy = newy;

            if (count == 0 or success) {
                break;
            }
        }

        self.qx = newx;
        self.qy = newy;
        self.qdx = dx;
        self.qdy = dy;
        self.curve_count = count;

        return success;
    }
};

pub const CubicEdge = struct {
    line: LineEdge,
    curve_count: i8,
    curve_shift: u8, // applied to all dx/ddx/dddx except for dshift exception
    dshift: u8, // applied to cdx and cdy
    cx: FDot16,
    cy: FDot16,
    cdx: FDot16,
    cdy: FDot16,
    cddx: FDot16,
    cddy: FDot16,
    cdddx: FDot16,
    cdddy: FDot16,
    c_last_x: FDot16,
    c_last_y: FDot16,

    pub fn init(points: []const Point, shift: i32) ?CubicEdge {
        var cubic = CubicEdge.new2(points, shift, true) orelse return null;
        if (cubic.update()) {
            return cubic;
        } else {
            return null;
        }
    }

    fn new2(points: []const Point, shift_in: i32, sort_y: bool) ?CubicEdge {
        var shift = shift_in;
        const scale: f32 = @floatFromInt(@as(i32, 1) << @intCast(shift + 6));
        var x0 = std.math.lossyCast(i32, points[0].x * scale);
        var y0 = std.math.lossyCast(i32, points[0].y * scale);
        var x1 = std.math.lossyCast(i32, points[1].x * scale);
        var y1 = std.math.lossyCast(i32, points[1].y * scale);
        var x2 = std.math.lossyCast(i32, points[2].x * scale);
        var y2 = std.math.lossyCast(i32, points[2].y * scale);
        var x3 = std.math.lossyCast(i32, points[3].x * scale);
        var y3 = std.math.lossyCast(i32, points[3].y * scale);

        var winding: i8 = 1;
        if (sort_y and y0 > y3) {
            std.mem.swap(i32, &x0, &x3);
            std.mem.swap(i32, &x1, &x2);
            std.mem.swap(i32, &y0, &y3);
            std.mem.swap(i32, &y1, &y2);
            winding = -1;
        }

        const top = fdot6.round(y0);
        const bot = fdot6.round(y3);

        // are we a zero-height cubic (line)?
        if (sort_y and top == bot) {
            return null;
        }

        // compute number of steps needed (1 << shift)
        {
            // Can't use (center of curve - center of baseline), since center-of-curve
            // need not be the max delta from the baseline (it could even be coincident)
            // so we try just looking at the two off-curve points
            const dx = cubicDeltaFromLine(x0, x1, x2, x3);
            const dy = cubicDeltaFromLine(y0, y1, y2, y3);
            // add 1 (by observation)
            shift = diffToShift(dx, dy, 2) + 1;
        }
        // need at least 1 subdivision for our bias trick
        std.debug.assert(shift > 0);
        if (shift > MAX_COEFF_SHIFT) {
            shift = MAX_COEFF_SHIFT;
        }

        // Since our in coming data is initially shifted down by 10 (or 8 in
        // antialias). That means the most we can shift up is 8. However, we
        // compute coefficients with a 3*, so the safest upshift is really 6
        var up_shift: i32 = 6; // largest safe value
        var down_shift = shift + up_shift - 10;
        if (down_shift < 0) {
            down_shift = 0;
            up_shift = 10 - shift;
        }

        const curve_count: i8 = math.wrapCast(i8, math.leftShift(-1, shift));
        const curve_shift: u8 = math.wrapCast(u8, shift);
        const dshift: u8 = math.wrapCast(u8, down_shift);

        var b = fdot6UpShift(3 * (x1 - x0), up_shift);
        var c = fdot6UpShift(3 * (x0 - x1 - x1 + x2), up_shift);
        var d = fdot6UpShift(x3 + 3 * (x1 - x2) - x0, up_shift);

        const cx = fdot6.toFdot16(x0);
        const cdx = b + (c >> @intCast(shift)) + (d >> @intCast(2 * shift)); // biased by shift
        const cddx = 2 * c + ((3 * d) >> @intCast(shift - 1)); // biased by 2*shift
        const cdddx = (3 * d) >> @intCast(shift - 1); // biased by 2*shift

        b = fdot6UpShift(3 * (y1 - y0), up_shift);
        c = fdot6UpShift(3 * (y0 - y1 - y1 + y2), up_shift);
        d = fdot6UpShift(y3 + 3 * (y1 - y2) - y0, up_shift);

        const cy = fdot6.toFdot16(y0);
        const cdy = b + (c >> @intCast(shift)) + (d >> @intCast(2 * shift)); // biased by shift
        const cddy = 2 * c + ((3 * d) >> @intCast(shift - 1)); // biased by 2*shift
        const cdddy = (3 * d) >> @intCast(shift - 1); // biased by 2*shift

        const c_last_x = fdot6.toFdot16(x3);
        const c_last_y = fdot6.toFdot16(y3);

        return CubicEdge{
            .line = LineEdge{
                .next = null,
                .prev = null,
                .x = 0,
                .dx = 0,
                .first_y = 0,
                .last_y = 0,
                .winding = winding,
            },
            .curve_count = curve_count,
            .curve_shift = curve_shift,
            .dshift = dshift,
            .cx = cx,
            .cy = cy,
            .cdx = cdx,
            .cdy = cdy,
            .cddx = cddx,
            .cddy = cddy,
            .cdddx = cdddx,
            .cdddy = cdddy,
            .c_last_x = c_last_x,
            .c_last_y = c_last_y,
        };
    }

    pub fn update(self: *CubicEdge) bool {
        var success: bool = undefined;
        var count = self.curve_count;
        var oldx = self.cx;
        var oldy = self.cy;
        var newx: FDot16 = undefined;
        var newy: FDot16 = undefined;
        const ddshift = self.curve_shift;
        const dshift = self.dshift;

        std.debug.assert(count < 0);

        while (true) {
            count += 1;
            if (count < 0) {
                newx = oldx + (self.cdx >> @intCast(dshift));
                self.cdx += self.cddx >> @intCast(ddshift);
                self.cddx += self.cdddx;

                newy = oldy + (self.cdy >> @intCast(dshift));
                self.cdy += self.cddy >> @intCast(ddshift);
                self.cddy += self.cdddy;
            } else {
                // last segment
                newx = self.c_last_x;
                newy = self.c_last_y;
            }

            // we want to say debug_assert(oldy <= newy), but our finite fixedpoint
            // doesn't always achieve that, so we have to explicitly pin it here.
            if (newy < oldy) {
                newy = oldy;
            }

            success = self.line.update(oldx, oldy, newx, newy);
            oldx = newx;
            oldy = newy;

            if (count == 0 or success) {
                break;
            }
        }

        self.cx = newx;
        self.cy = newy;
        self.curve_count = count;

        return success;
    }
};

// This correctly favors the lower-pixel when y0 is on a 1/2 pixel boundary
fn computeDy(top: FDot6, y0: FDot6) FDot6 {
    return math.leftShift(top, 6) + 32 - y0;
}

fn diffToShift(dx: FDot6, dy: FDot6, shift_aa: i32) i32 {
    // cheap calc of distance from center of p0-p2 to the center of the curve
    var dist = cheapDistance(dx, dy);

    // shift down dist (it is currently in dot6)
    // down by 3 should give us 1/8 pixel accuracy (assuming our dist is accurate...)
    // this is chosen by heuristic: make it as big as possible (to minimize segments)
    // ... but small enough so that our curves still look smooth
    // When shift > 0, we're using AA and everything is scaled up so we can
    // lower the accuracy.
    dist = (dist + (@as(i32, 1) << @intCast(2 + shift_aa))) >> @intCast(3 + shift_aa);

    // each subdivision (shift value) cuts this dist (error) by 1/4
    const lz: i32 = @clz(@as(u32, @bitCast(dist)));
    return (32 - lz) >> 1;
}

fn cheapDistance(dx_in: FDot6, dy_in: FDot6) FDot6 {
    const dx = if (dx_in < 0) -dx_in else dx_in;
    const dy = if (dy_in < 0) -dy_in else dy_in;
    // return max + min/2
    if (dx > dy) {
        return dx + (dy >> 1);
    } else {
        return dy + (dx >> 1);
    }
}

// In LineEdge::new, QuadraticEdge::new, CubicEdge::new, the first thing we do is to convert
// the points into FDot6. This is modulated by the shift parameter, which
// will either be 0, or something like 2 for antialiasing.
//
// In the float case, we want to turn the float into .6 by saying pt * 64,
// or pt * 256 for antialiasing. This is implemented as 1 << (shift + 6).
//
// In the fixed case, we want to turn the fixed into .6 by saying pt >> 10,
// or pt >> 8 for antialiasing. This is implemented as pt >> (10 - shift).
fn fdot6ToFixedDiv2(value: FDot6) FDot16 {
    // we want to return SkFDot6ToFixed(value >> 1), but we don't want to throw
    // away data in value, so just perform a modify up-shift
    return math.leftShift(value, 16 - 6 - 1);
}

fn fdot6UpShift(x: FDot6, up_shift: i32) i32 {
    std.debug.assert((math.leftShift(x, up_shift) >> @intCast(up_shift)) == x);
    return math.leftShift(x, up_shift);
}

fn absI32(x: i32) i32 {
    return if (x < 0) -x else x;
}

// f(1/3) = (8a + 12b + 6c + d) / 27
// f(2/3) = (a + 6b + 12c + 8d) / 27
//
// f(1/3)-b = (8a - 15b + 6c + d) / 27
// f(2/3)-c = (a + 6b - 15c + 8d) / 27
//
// use 16/512 to approximate 1/27
fn cubicDeltaFromLine(a: FDot6, b: FDot6, c: FDot6, d: FDot6) FDot6 {
    // since our parameters may be negative, we don't use <<
    const one_third = ((a * 8 - b * 15 + 6 * c + d) * 19) >> 9;
    const two_third = ((a + 6 * b - c * 15 + d * 8) * 19) >> 9;

    return @max(absI32(one_third), absI32(two_third));
}
