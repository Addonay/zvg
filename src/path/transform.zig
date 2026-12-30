//! Port of tiny-skia/path/src/transform.rs: a 2D affine transform.
const std = @import("std");
const scalar = @import("scalar.zig");
const root = @import("root.zig");
const Point = root.Point;
const NonZeroRect = @import("rect.zig").NonZeroRect;

/// An affine transform. Maps (x, y) to (sx*x + kx*y + tx, ky*x + sy*y + ty).
pub const Transform = struct {
    sx: f32,
    kx: f32,
    ky: f32,
    sy: f32,
    tx: f32,
    ty: f32,

    pub const identity: Transform = .{ .sx = 1.0, .kx = 0.0, .ky = 0.0, .sy = 1.0, .tx = 0.0, .ty = 0.0 };

    pub fn fromRow(sx: f32, ky: f32, kx: f32, sy: f32, tx: f32, ty: f32) Transform {
        return .{ .sx = sx, .ky = ky, .kx = kx, .sy = sy, .tx = tx, .ty = ty };
    }

    pub fn fromTranslate(tx: f32, ty: f32) Transform {
        return Transform.fromRow(1.0, 0.0, 0.0, 1.0, tx, ty);
    }

    pub fn fromScale(sx: f32, sy: f32) Transform {
        return Transform.fromRow(sx, 0.0, 0.0, sy, 0.0, 0.0);
    }

    pub fn fromSkew(kx: f32, ky: f32) Transform {
        return Transform.fromRow(1.0, ky, kx, 1.0, 0.0, 0.0);
    }

    pub fn fromRotate(angle: f32) Transform {
        const rads_per_deg: f32 = @as(f32, std.math.pi) / 180.0;
        const v = angle * rads_per_deg;
        const a = @cos(v);
        const b = @sin(v);
        const c = -b;
        const d = a;
        return Transform.fromRow(a, b, c, d, 0.0, 0.0);
    }

    pub fn fromRotateAt(angle: f32, tx: f32, ty: f32) Transform {
        var ts: Transform = .identity;
        ts = ts.preTranslate(tx, ty);
        ts = ts.preConcat(Transform.fromRotate(angle));
        ts = ts.preTranslate(-tx, -ty);
        return ts;
    }

    pub fn fromBbox(bbox: NonZeroRect) Transform {
        return Transform.fromRow(bbox.width(), 0.0, 0.0, bbox.height(), bbox.x(), bbox.y());
    }

    pub fn isFinite(self: Transform) bool {
        return std.math.isFinite(self.sx) and
            std.math.isFinite(self.ky) and
            std.math.isFinite(self.kx) and
            std.math.isFinite(self.sy) and
            std.math.isFinite(self.tx) and
            std.math.isFinite(self.ty);
    }

    pub fn isValid(self: Transform) bool {
        if (self.isFinite()) {
            const s = self.getScale();
            return !(scalar.isNearlyZeroWithinTolerance(s[0], std.math.floatEps(f32)) or
                scalar.isNearlyZeroWithinTolerance(s[1], std.math.floatEps(f32)));
        } else {
            return false;
        }
    }

    pub fn isIdentity(self: Transform) bool {
        return self.sx == 1.0 and self.kx == 0.0 and self.ky == 0.0 and
            self.sy == 1.0 and self.tx == 0.0 and self.ty == 0.0;
    }

    pub fn isScale(self: Transform) bool {
        return self.hasScale() and !self.hasSkew() and !self.hasTranslate();
    }

    pub fn isSkew(self: Transform) bool {
        return !self.hasScale() and self.hasSkew() and !self.hasTranslate();
    }

    pub fn isTranslate(self: Transform) bool {
        return !self.hasScale() and !self.hasSkew() and self.hasTranslate();
    }

    pub fn isScaleTranslate(self: Transform) bool {
        return (self.hasScale() or self.hasTranslate()) and !self.hasSkew();
    }

    pub fn hasScale(self: Transform) bool {
        return self.sx != 1.0 or self.sy != 1.0;
    }

    pub fn hasSkew(self: Transform) bool {
        return self.kx != 0.0 or self.ky != 0.0;
    }

    pub fn hasTranslate(self: Transform) bool {
        return self.tx != 0.0 or self.ty != 0.0;
    }

    /// Returns the scale on x and y, as a tuple.
    pub fn getScale(self: Transform) struct { f32, f32 } {
        const x_scale = @sqrt(self.sx * self.sx + self.kx * self.kx);
        const y_scale = @sqrt(self.ky * self.ky + self.sy * self.sy);
        return .{ x_scale, y_scale };
    }

    pub fn preScale(self: Transform, sx: f32, sy: f32) Transform {
        return self.preConcat(Transform.fromScale(sx, sy));
    }

    pub fn postScale(self: Transform, sx: f32, sy: f32) Transform {
        return self.postConcat(Transform.fromScale(sx, sy));
    }

    pub fn preTranslate(self: Transform, tx: f32, ty: f32) Transform {
        return self.preConcat(Transform.fromTranslate(tx, ty));
    }

    pub fn postTranslate(self: Transform, tx: f32, ty: f32) Transform {
        return self.postConcat(Transform.fromTranslate(tx, ty));
    }

    pub fn preRotate(self: Transform, angle: f32) Transform {
        return self.preConcat(Transform.fromRotate(angle));
    }

    pub fn postRotate(self: Transform, angle: f32) Transform {
        return self.postConcat(Transform.fromRotate(angle));
    }

    pub fn preRotateAt(self: Transform, angle: f32, tx: f32, ty: f32) Transform {
        return self.preConcat(Transform.fromRotateAt(angle, tx, ty));
    }

    pub fn postRotateAt(self: Transform, angle: f32, tx: f32, ty: f32) Transform {
        return self.postConcat(Transform.fromRotateAt(angle, tx, ty));
    }

    pub fn preConcat(self: Transform, other: Transform) Transform {
        return concat(self, other);
    }

    pub fn postConcat(self: Transform, other: Transform) Transform {
        return concat(other, self);
    }

    pub fn fromSinCos(sin: f32, cos: f32) Transform {
        return Transform.fromRow(cos, sin, -sin, cos, 0.0, 0.0);
    }

    pub fn mapPoint(self: Transform, point: *Point) void {
        if (self.isIdentity()) {
            // Do nothing.
        } else if (self.isTranslate()) {
            point.x += self.tx;
            point.y += self.ty;
        } else if (self.isScaleTranslate()) {
            point.x = point.x * self.sx + self.tx;
            point.y = point.y * self.sy + self.ty;
        } else {
            const x = point.x * self.sx + point.y * self.kx + self.tx;
            const y = point.x * self.ky + point.y * self.sy + self.ty;
            point.x = x;
            point.y = y;
        }
    }

    pub fn mapPoints(self: Transform, points: []Point) void {
        if (points.len == 0) {
            return;
        }
        // TODO: simd
        if (self.isIdentity()) {
            // Do nothing.
        } else if (self.isTranslate()) {
            for (points) |*p| {
                p.x += self.tx;
                p.y += self.ty;
            }
        } else if (self.isScaleTranslate()) {
            for (points) |*p| {
                p.x = p.x * self.sx + self.tx;
                p.y = p.y * self.sy + self.ty;
            }
        } else {
            for (points) |*p| {
                const x = p.x * self.sx + p.y * self.kx + self.tx;
                const y = p.x * self.ky + p.y * self.sy + self.ty;
                p.x = x;
                p.y = y;
            }
        }
    }

    pub fn invert(self: Transform) ?Transform {
        // Allow the trivial case to be inlined.
        if (self.isIdentity()) {
            return self;
        }
        return invertInner(self);
    }
};

fn invertInner(ts: Transform) ?Transform {
    std.debug.assert(!ts.isIdentity());
    if (ts.isScaleTranslate()) {
        if (ts.hasScale()) {
            const inv_x = scalar.invert(ts.sx);
            const inv_y = scalar.invert(ts.sy);
            return Transform.fromRow(
                inv_x,
                0.0,
                0.0,
                inv_y,
                -ts.tx * inv_x,
                -ts.ty * inv_y,
            );
        } else {
            // Translate only.
            return Transform.fromTranslate(-ts.tx, -ts.ty);
        }
    } else {
        const inv_det = invDeterminant(ts) orelse return null;
        const inv_ts = computeInv(ts, inv_det);
        if (inv_ts.isFinite()) {
            return inv_ts;
        } else {
            return null;
        }
    }
}

fn invDeterminant(ts: Transform) ?f64 {
    const det = dcross(@as(f64, ts.sx), @as(f64, ts.sy), @as(f64, ts.kx), @as(f64, ts.ky));
    // Since the determinant is on the order of the cube of the matrix members,
    // compare to the cube of the default nearly-zero constant.
    const tolerance = scalar.SCALAR_NEARLY_ZERO * scalar.SCALAR_NEARLY_ZERO * scalar.SCALAR_NEARLY_ZERO;
    if (scalar.isNearlyZeroWithinTolerance(@floatCast(det), tolerance)) {
        return null;
    } else {
        return 1.0 / det;
    }
}

fn computeInv(ts: Transform, inv_det: f64) Transform {
    return Transform.fromRow(
        @floatCast(@as(f64, ts.sy) * inv_det),
        @floatCast(-@as(f64, ts.ky) * inv_det),
        @floatCast(-@as(f64, ts.kx) * inv_det),
        @floatCast(@as(f64, ts.sx) * inv_det),
        dcrossDscale(ts.kx, ts.ty, ts.sy, ts.tx, inv_det),
        dcrossDscale(ts.ky, ts.tx, ts.sx, ts.ty, inv_det),
    );
}

fn dcross(a: f64, b: f64, c: f64, d: f64) f64 {
    return a * b - c * d;
}

fn dcrossDscale(a: f32, b: f32, c: f32, d: f32, scale: f64) f32 {
    return @floatCast(dcross(@as(f64, a), @as(f64, b), @as(f64, c), @as(f64, d)) * scale);
}

fn concat(a: Transform, b: Transform) Transform {
    if (a.isIdentity()) {
        return b;
    } else if (b.isIdentity()) {
        return a;
    } else if (!a.hasSkew() and !b.hasSkew()) {
        // Just scale and translate.
        return Transform.fromRow(
            a.sx * b.sx,
            0.0,
            0.0,
            a.sy * b.sy,
            a.sx * b.tx + a.tx,
            a.sy * b.ty + a.ty,
        );
    } else {
        return Transform.fromRow(
            mulAddMul(a.sx, b.sx, a.kx, b.ky),
            mulAddMul(a.ky, b.sx, a.sy, b.ky),
            mulAddMul(a.sx, b.kx, a.kx, b.sy),
            mulAddMul(a.ky, b.kx, a.sy, b.sy),
            mulAddMul(a.sx, b.tx, a.kx, b.ty) + a.tx,
            mulAddMul(a.ky, b.tx, a.sy, b.ty) + a.ty,
        );
    }
}

fn mulAddMul(a: f32, b: f32, c: f32, d: f32) f32 {
    return @floatCast(@as(f64, a) * @as(f64, b) + @as(f64, c) * @as(f64, d));
}

test "Transform constructors and predicates" {
    try std.testing.expectEqual(Transform.identity, Transform.fromRow(1.0, 0.0, 0.0, 1.0, 0.0, 0.0));
    try std.testing.expectEqual(Transform.fromScale(1.0, 2.0), Transform.fromRow(1.0, 0.0, 0.0, 2.0, 0.0, 0.0));
    try std.testing.expectEqual(Transform.fromSkew(2.0, 3.0), Transform.fromRow(1.0, 3.0, 2.0, 1.0, 0.0, 0.0));
    try std.testing.expectEqual(Transform.fromTranslate(5.0, 6.0), Transform.fromRow(1.0, 0.0, 0.0, 1.0, 5.0, 6.0));

    const ts: Transform = .identity;
    try std.testing.expect(ts.isIdentity());
    try std.testing.expect(!ts.isScale());
    try std.testing.expect(!ts.isSkew());
    try std.testing.expect(!ts.isTranslate());
    try std.testing.expect(!ts.isScaleTranslate());
    try std.testing.expect(!ts.hasScale());
    try std.testing.expect(!ts.hasSkew());
    try std.testing.expect(!ts.hasTranslate());

    const ts2 = Transform.fromScale(2.0, 3.0);
    try std.testing.expect(!ts2.isIdentity());
    try std.testing.expect(ts2.isScale());
    try std.testing.expect(ts2.isScaleTranslate());
    try std.testing.expect(ts2.hasScale());

    const ts3 = Transform.fromSkew(2.0, 3.0);
    try std.testing.expect(ts3.isSkew());
    try std.testing.expect(ts3.hasSkew());

    const ts4 = Transform.fromTranslate(2.0, 3.0);
    try std.testing.expect(ts4.isTranslate());
    try std.testing.expect(ts4.hasTranslate());

    const ts5 = Transform.fromRow(1.0, 2.0, 3.0, 4.0, 5.0, 6.0);
    try std.testing.expect(!ts5.isIdentity());
    try std.testing.expect(!ts5.isScale());
    try std.testing.expect(!ts5.isSkew());
    try std.testing.expect(!ts5.isTranslate());
    try std.testing.expect(!ts5.isScaleTranslate());
    try std.testing.expect(ts5.hasScale());
    try std.testing.expect(ts5.hasSkew());
    try std.testing.expect(ts5.hasTranslate());
}

test "Transform concat" {
    var ts = Transform.fromRow(1.2, 3.4, -5.6, -7.8, 1.2, 3.4);
    ts = ts.preScale(2.0, -4.0);
    try std.testing.expectEqual(Transform.fromRow(2.4, 6.8, 22.4, 31.2, 1.2, 3.4), ts);

    var ts2 = Transform.fromRow(1.2, 3.4, -5.6, -7.8, 1.2, 3.4);
    ts2 = ts2.postScale(2.0, -4.0);
    try std.testing.expectEqual(Transform.fromRow(2.4, -13.6, -11.2, 31.2, 2.4, -13.6), ts2);
}
