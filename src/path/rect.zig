//! Port of tiny-skia/path/src/rect.rs: `IntRect`, `Rect` and `NonZeroRect`.
//! Rust's `FiniteF32` checks are done by `fromLtrb`, so the fields are plain f32.
const std = @import("std");
const scalar = @import("scalar.zig");
const root = @import("root.zig");
const Point = root.Point;
const Size = @import("size.zig").Size;
const IntSize = @import("size.zig").IntSize;
const Transform = @import("transform.zig").Transform;

/// An integer rectangle. Width and height are in 1..=i32::MAX, and
/// x+width and y+height do not overflow.
pub const IntRect = struct {
    x: i32,
    y: i32,
    width: u32,
    height: u32,

    /// Creates a new `IntRect`.
    pub fn fromXywh(x: i32, y: i32, width: u32, height: u32) ?IntRect {
        const w_i32 = std.math.cast(i32, width) orelse return null;
        const h_i32 = std.math.cast(i32, height) orelse return null;
        _ = std.math.add(i32, x, w_i32) catch return null;
        _ = std.math.add(i32, y, h_i32) catch return null;
        if (width == 0 or height == 0) return null;
        return .{ .x = x, .y = y, .width = width, .height = height };
    }

    /// Creates a new `IntRect` from its edges.
    pub fn fromLtrb(l: i32, t: i32, r: i32, b: i32) ?IntRect {
        const dw = std.math.sub(i32, r, l) catch return null;
        const width = std.math.cast(u32, dw) orelse return null;
        const dh = std.math.sub(i32, b, t) catch return null;
        const height = std.math.cast(u32, dh) orelse return null;
        return fromXywh(l, t, width, height);
    }

    pub fn left(self: IntRect) i32 {
        return self.x;
    }

    pub fn top(self: IntRect) i32 {
        return self.y;
    }

    /// Returns rect's right edge. No overflow is guaranteed by the constructors.
    pub fn right(self: IntRect) i32 {
        return self.x + @as(i32, @intCast(self.width));
    }

    /// Returns rect's bottom edge. No overflow is guaranteed by the constructors.
    pub fn bottom(self: IntRect) i32 {
        return self.y + @as(i32, @intCast(self.height));
    }

    /// Returns rect's size.
    pub fn size(self: IntRect) IntSize {
        return IntSize.fromWhSafe(self.width, self.height);
    }

    /// Checks that the rect completely includes `other`.
    pub fn contains(self: IntRect, other: IntRect) bool {
        return self.x <= other.x and
            self.y <= other.y and
            self.right() >= other.right() and
            self.bottom() >= other.bottom();
    }

    /// Returns an intersection of two rectangles, or null when there is none.
    pub fn intersect(self: IntRect, other: IntRect) ?IntRect {
        const l = @max(self.x, other.x);
        const t = @max(self.y, other.y);
        const r = @min(self.right(), other.right());
        const b = @min(self.bottom(), other.bottom());
        const dw = std.math.sub(i32, r, l) catch return null;
        const w = std.math.cast(u32, dw) orelse return null;
        const dh = std.math.sub(i32, b, t) catch return null;
        const h = std.math.cast(u32, dh) orelse return null;
        return fromXywh(l, t, w, h);
    }

    /// Insets the rectangle.
    pub fn inset(self: IntRect, dx: i32, dy: i32) ?IntRect {
        return fromLtrb(
            self.left() +% dx,
            self.top() +% dy,
            self.right() -% dx,
            self.bottom() -% dy,
        );
    }

    /// Outsets the rectangle.
    pub fn makeOutset(self: IntRect, dx: i32, dy: i32) ?IntRect {
        return fromLtrb(
            self.left() -| dx,
            self.top() -| dy,
            self.right() +| dx,
            self.bottom() +| dy,
        );
    }

    /// Translates the rect by the specified offset.
    pub fn translate(self: IntRect, tx: i32, ty: i32) ?IntRect {
        return fromXywh(self.x +% tx, self.y +% ty, self.width, self.height);
    }

    /// Translates the rect to the specified position.
    pub fn translateTo(self: IntRect, x: i32, y: i32) ?IntRect {
        return fromXywh(x, y, self.width, self.height);
    }

    /// Converts into `Rect`. Cannot fail, because `IntRect` is always valid.
    pub fn toRect(self: IntRect) Rect {
        return Rect.fromLtrb(
            @as(f32, @floatFromInt(self.x)),
            @as(f32, @floatFromInt(self.y)),
            @as(f32, @floatFromInt(self.x)) + @as(f32, @floatFromInt(self.width)),
            @as(f32, @floatFromInt(self.y)) + @as(f32, @floatFromInt(self.height)),
        ).?;
    }
};

/// A rectangle defined by left, top, right and bottom edges.
///
/// Can have zero width and/or height, but not a negative one. All values are
/// finite, left <= right, top <= bottom, and width and height are <= f32::MAX.
pub const Rect = struct {
    left: f32,
    top: f32,
    right: f32,
    bottom: f32,

    /// Creates new `Rect`.
    pub fn fromLtrb(l: f32, t: f32, r: f32, b: f32) ?Rect {
        if (!std.math.isFinite(l) or !std.math.isFinite(t) or !std.math.isFinite(r) or !std.math.isFinite(b)) return null;
        if (l <= r and t <= b) {
            // Width and height must not overflow.
            _ = checkedF32Sub(r, l) orelse return null;
            _ = checkedF32Sub(b, t) orelse return null;
            return .{ .left = l, .top = t, .right = r, .bottom = b };
        } else {
            return null;
        }
    }

    /// Creates new `Rect`.
    pub fn fromXywh(x0: f32, y0: f32, w: f32, h: f32) ?Rect {
        return Rect.fromLtrb(x0, y0, w + x0, h + y0);
    }

    pub fn x(self: Rect) f32 {
        return self.left;
    }

    pub fn y(self: Rect) f32 {
        return self.top;
    }

    pub fn width(self: Rect) f32 {
        return self.right - self.left;
    }

    pub fn height(self: Rect) f32 {
        return self.bottom - self.top;
    }

    /// Returns true if the rect is empty.
    pub fn isEmpty(self: Rect) bool {
        return self.left == self.right or self.top == self.bottom;
    }

    /// Converts into an `IntRect` by adding 0.5 and discarding the fractional portion.
    /// Width and height are at least 1.
    pub fn round(self: Rect) ?IntRect {
        const l = scalar.saturateRound(self.left);
        const t = scalar.saturateRound(self.top);
        const r = scalar.saturateRound(self.right);
        const b = scalar.saturateRound(self.bottom);
        return IntRect.fromXywh(
            l,
            t,
            @intCast(@max(@as(i32, 1), r -| l)),
            @intCast(@max(@as(i32, 1), b -| t)),
        );
    }

    /// Converts into an `IntRect` rounding outwards. Width and height are at least 1.
    pub fn roundOut(self: Rect) ?IntRect {
        const l = scalar.saturateFloor(self.left);
        const t = scalar.saturateFloor(self.top);
        const r = scalar.saturateCeil(self.right);
        const b = scalar.saturateCeil(self.bottom);
        return IntRect.fromXywh(
            l,
            t,
            @intCast(@max(@as(i32, 1), r -| l)),
            @intCast(@max(@as(i32, 1), b -| t)),
        );
    }

    /// Returns an intersection of two rectangles, or null when there is none.
    pub fn intersect(self: Rect, other: Rect) ?Rect {
        const l = scalar.stdMax(self.x(), other.x());
        const t = scalar.stdMax(self.y(), other.y());
        const r = scalar.stdMin(self.right, other.right);
        const b = scalar.stdMin(self.bottom, other.bottom);
        return Rect.fromLtrb(l, t, r, b);
    }

    /// Returns the union of two rectangles, or null if the width or height would overflow.
    pub fn join(self: Rect, other: Rect) ?Rect {
        if (other.isEmpty()) {
            return self;
        }
        if (self.isEmpty()) {
            return other;
        }
        const l = scalar.stdMin(self.x(), other.x());
        const t = scalar.stdMin(self.y(), other.y());
        const r = scalar.stdMax(self.right, other.right);
        const b = scalar.stdMax(self.bottom, other.bottom);
        return Rect.fromLtrb(l, t, r, b);
    }

    /// Creates a Rect from a Point array. Returns null if the count is zero or
    /// if the array contains an infinity or NaN.
    pub fn fromPoints(points: []const Point) ?Rect {
        var offset: usize = 0;
        var min: scalar.f32x4 = undefined;
        var max: scalar.f32x4 = undefined;

        // Handle trivial-size lists without creating vectors, since they won't
        // actually use the vector min/max code.
        switch (points.len) {
            0 => return null,
            1 => {
                const pt = points[0];
                return Rect.fromXywh(pt.x, pt.y, 0.0, 0.0);
            },
            2 => {
                const p0 = points[0];
                const p1 = points[1];
                // Avoid min/max to preserve a NaN for rejection by fromLtrb.
                const l, const r = if (p0.x < p1.x) .{ p0.x, p1.x } else .{ p1.x, p0.x };
                const t, const b = if (p0.y < p1.y) .{ p0.y, p1.y } else .{ p1.y, p0.y };
                return Rect.fromLtrb(l, t, r, b);
            },
            else => {},
        }

        if (points.len & 1 != 0) {
            const pt = points[0];
            min = .{ pt.x, pt.y, pt.x, pt.y };
            max = min;
            offset = 1;
        } else {
            const pt0 = points[0];
            const pt1 = points[1];
            min = .{ pt0.x, pt0.y, pt1.x, pt1.y };
            max = min;
            offset = 2;
        }

        var accum: scalar.f32x4 = @splat(0.0);
        while (offset != points.len) {
            const pt0 = points[offset + 0];
            const pt1 = points[offset + 1];
            const xy: scalar.f32x4 = .{ pt0.x, pt0.y, pt1.x, pt1.y };
            accum *= xy;
            min = f32x4Min(min, xy);
            max = f32x4Max(max, xy);
            offset += 2;
        }

        const zero: scalar.f32x4 = @splat(0.0);
        const all_finite = @reduce(.And, accum * zero == zero);
        if (all_finite) {
            return Rect.fromLtrb(
                scalar.stdMin(min[0], min[2]),
                scalar.stdMin(min[1], min[3]),
                scalar.stdMax(max[0], max[2]),
                scalar.stdMax(max[1], max[3]),
            );
        } else {
            return null;
        }
    }

    /// Insets the rectangle by the specified offset.
    pub fn inset(self: Rect, dx: f32, dy: f32) ?Rect {
        return Rect.fromLtrb(
            self.left + dx,
            self.top + dy,
            self.right - dx,
            self.bottom - dy,
        );
    }

    /// Outsets the rectangle by the specified offset.
    pub fn outset(self: Rect, dx: f32, dy: f32) ?Rect {
        return self.inset(-dx, -dy);
    }

    /// Transforms the rect using the provided `Transform`. If the transform is
    /// a skew, the result is a bounding box around the skewed rectangle.
    pub fn transform(self: Rect, ts: Transform) ?Rect {
        if (ts.isIdentity()) {
            return self;
        } else if (ts.hasSkew()) {
            // We need to transform all 4 corners.
            const lt = Point.fromXy(self.left, self.top);
            const rt = Point.fromXy(self.right, self.top);
            const lb = Point.fromXy(self.left, self.bottom);
            const rb = Point.fromXy(self.right, self.bottom);
            var pts = [4]Point{ lt, rt, lb, rb };
            ts.mapPoints(&pts);
            return fromPoints(&pts);
        } else {
            // Faster (more common) case.
            const lt = Point.fromXy(self.left, self.top);
            const rb = Point.fromXy(self.right, self.bottom);
            var pts = [2]Point{ lt, rb };
            ts.mapPoints(&pts);
            return fromPoints(&pts);
        }
    }

    pub fn bboxTransform(self: Rect, bbox: NonZeroRect) ?Rect {
        const nx = self.x() * bbox.width() + bbox.x();
        const ny = self.y() * bbox.height() + bbox.y();
        const nw = self.width() * bbox.width();
        const nh = self.height() * bbox.height();
        return Rect.fromXywh(nx, ny, nw, nh);
    }

    pub fn toNonZeroRect(self: Rect) ?NonZeroRect {
        return NonZeroRect.fromXywh(self.x(), self.y(), self.width(), self.height());
    }
};

/// A rectangle with a non-zero, positive width and height.
pub const NonZeroRect = struct {
    left: f32,
    top: f32,
    right: f32,
    bottom: f32,

    pub fn fromLtrb(l: f32, t: f32, r: f32, b: f32) ?NonZeroRect {
        if (!std.math.isFinite(l) or !std.math.isFinite(t) or !std.math.isFinite(r) or !std.math.isFinite(b)) return null;
        if (l < r and t < b) {
            // Width and height must not overflow.
            _ = checkedF32Sub(r, l) orelse return null;
            _ = checkedF32Sub(b, t) orelse return null;
            return .{ .left = l, .top = t, .right = r, .bottom = b };
        } else {
            return null;
        }
    }

    pub fn fromXywh(x0: f32, y0: f32, w: f32, h: f32) ?NonZeroRect {
        return NonZeroRect.fromLtrb(x0, y0, w + x0, h + y0);
    }

    pub fn x(self: NonZeroRect) f32 {
        return self.left;
    }

    pub fn y(self: NonZeroRect) f32 {
        return self.top;
    }

    pub fn width(self: NonZeroRect) f32 {
        return self.right - self.left;
    }

    pub fn height(self: NonZeroRect) f32 {
        return self.bottom - self.top;
    }

    /// The size of the rect. Its width and height are finite and positive.
    pub fn size(self: NonZeroRect) Size {
        return Size.fromWh(self.width(), self.height()).?;
    }

    pub fn translateTo(self: NonZeroRect, x_pos: f32, y_pos: f32) ?NonZeroRect {
        return NonZeroRect.fromXywh(x_pos, y_pos, self.width(), self.height());
    }

    pub fn transform(self: NonZeroRect, ts: Transform) ?NonZeroRect {
        if (ts.isIdentity()) {
            return self;
        } else {
            const r = self.toRect().transform(ts) orelse return null;
            return r.toNonZeroRect();
        }
    }

    pub fn bboxTransform(self: NonZeroRect, bbox: NonZeroRect) ?NonZeroRect {
        const nx = self.x() * bbox.width() + bbox.x();
        const ny = self.y() * bbox.height() + bbox.y();
        const nw = self.width() * bbox.width();
        const nh = self.height() * bbox.height();
        return NonZeroRect.fromXywh(nx, ny, nw, nh);
    }

    /// Cannot fail: the edges are finite and ordered.
    pub fn toRect(self: NonZeroRect) Rect {
        return Rect.fromXywh(self.x(), self.y(), self.width(), self.height()).?;
    }

    pub fn toIntRect(self: NonZeroRect) ?IntRect {
        return IntRect.fromXywh(
            std.math.lossyCast(i32, @floor(self.x())),
            std.math.lossyCast(i32, @floor(self.y())),
            @max(@as(u32, 1), std.math.lossyCast(u32, @ceil(self.width()))),
            @max(@as(u32, 1), std.math.lossyCast(u32, @ceil(self.height()))),
        );
    }
};

/// Rust's `f32::min` element-wise, for `f32x4`.
fn f32x4Min(a: scalar.f32x4, b: scalar.f32x4) scalar.f32x4 {
    return .{
        scalar.stdMin(a[0], b[0]),
        scalar.stdMin(a[1], b[1]),
        scalar.stdMin(a[2], b[2]),
        scalar.stdMin(a[3], b[3]),
    };
}

/// Rust's `f32::max` element-wise, for `f32x4`.
fn f32x4Max(a: scalar.f32x4, b: scalar.f32x4) scalar.f32x4 {
    return .{
        scalar.stdMax(a[0], b[0]),
        scalar.stdMax(a[1], b[1]),
        scalar.stdMax(a[2], b[2]),
        scalar.stdMax(a[3], b[3]),
    };
}

/// Returns `a - b` in f64, rounded to f32, when the result is finite and
/// within the f32 range.
fn checkedF32Sub(a: f32, b: f32) ?f32 {
    const n: f64 = @as(f64, a) - @as(f64, b);
    // Not sure if this is perfectly correct.
    if (n > -@as(f64, std.math.floatMax(f32)) and n < @as(f64, std.math.floatMax(f32))) {
        return @floatCast(n);
    } else {
        return null;
    }
}

test "IntRect" {
    const IR = IntRect;
    try std.testing.expectEqual(@as(?IntRect, null), IR.fromXywh(0, 0, 0, 0));
    try std.testing.expectEqual(@as(?IntRect, null), IR.fromXywh(0, 0, 1, 0));
    try std.testing.expectEqual(@as(?IntRect, null), IR.fromXywh(0, 0, 0, 1));
    try std.testing.expectEqual(@as(?IntRect, null), IR.fromXywh(0, 0, std.math.maxInt(u32), std.math.maxInt(u32)));
    try std.testing.expectEqual(@as(?IntRect, null), IR.fromXywh(0, 0, 1, std.math.maxInt(u32)));
    try std.testing.expectEqual(@as(?IntRect, null), IR.fromXywh(0, 0, std.math.maxInt(u32), 1));
    try std.testing.expectEqual(@as(?IntRect, null), IR.fromXywh(std.math.maxInt(i32), 0, 1, 1));
    try std.testing.expectEqual(@as(?IntRect, null), IR.fromXywh(0, std.math.maxInt(i32), 1, 1));
    {
        // No intersection.
        const r1 = IR.fromXywh(1, 2, 3, 4).?;
        const r2 = IR.fromXywh(11, 12, 13, 14).?;
        try std.testing.expectEqual(@as(?IntRect, null), r1.intersect(r2));
    }
    {
        // Second inside the first one.
        const r1 = IR.fromXywh(1, 2, 30, 40).?;
        const r2 = IR.fromXywh(11, 12, 13, 14).?;
        try std.testing.expectEqual(IR.fromXywh(11, 12, 13, 14), r1.intersect(r2));
    }
    {
        // Partial overlap.
        const r1 = IR.fromXywh(1, 2, 30, 40).?;
        const r2 = IR.fromXywh(11, 12, 50, 60).?;
        try std.testing.expectEqual(IR.fromXywh(11, 12, 20, 30), r1.intersect(r2));
    }
}

test "Rect" {
    try std.testing.expectEqual(@as(?Rect, null), Rect.fromLtrb(10.0, 10.0, 5.0, 10.0));
    try std.testing.expectEqual(@as(?Rect, null), Rect.fromLtrb(10.0, 10.0, 10.0, 5.0));
    try std.testing.expectEqual(@as(?Rect, null), Rect.fromLtrb(std.math.nan(f32), 10.0, 10.0, 10.0));
    try std.testing.expectEqual(@as(?Rect, null), Rect.fromLtrb(10.0, std.math.nan(f32), 10.0, 10.0));
    try std.testing.expectEqual(@as(?Rect, null), Rect.fromLtrb(10.0, 10.0, std.math.nan(f32), 10.0));
    try std.testing.expectEqual(@as(?Rect, null), Rect.fromLtrb(10.0, 10.0, 10.0, std.math.nan(f32)));
    try std.testing.expectEqual(@as(?Rect, null), Rect.fromLtrb(10.0, 10.0, 10.0, std.math.inf(f32)));
    const rect = Rect.fromLtrb(10.0, 20.0, 30.0, 40.0).?;
    try std.testing.expectEqual(@as(f32, 10.0), rect.left);
    try std.testing.expectEqual(@as(f32, 20.0), rect.top);
    try std.testing.expectEqual(@as(f32, 30.0), rect.right);
    try std.testing.expectEqual(@as(f32, 40.0), rect.bottom);
    try std.testing.expectEqual(@as(f32, 20.0), rect.width());
    try std.testing.expectEqual(@as(f32, 20.0), rect.height());
    const rect2 = Rect.fromLtrb(-30.0, 20.0, -10.0, 40.0).?;
    try std.testing.expectEqual(@as(f32, 20.0), rect2.width());
    try std.testing.expectEqual(@as(f32, 20.0), rect2.height());
}

test "Rect transform" {
    // Tests based on 2x2 rectangle.
    const rect = Rect.fromLtrb(1.0, 2.0, 3.0, 4.0).?;
    const ts: Transform = .identity;
    try std.testing.expectEqual(rect, rect.transform(ts).?);

    // Scale x by 1x, y by 2x.
    const ts2 = Transform.fromScale(1.0, 2.0);
    const rect_ts = Rect.fromLtrb(1.0, 4.0, 3.0, 8.0).?;
    try std.testing.expectEqual(rect_ts, rect.transform(ts2).?);

    // Skew box along x-axis.
    const ts3 = Transform.fromSkew(1.0, 0.0);
    const bounding_rect = Rect.fromLtrb(3.0, 2.0, 7.0, 4.0).?;
    try std.testing.expectEqual(bounding_rect, rect.transform(ts3).?);

    // Skew box along y-axis.
    const ts4 = Transform.fromSkew(0.0, 2.0);
    const bounding_rect2 = Rect.fromLtrb(1.0, 4.0, 3.0, 10.0).?;
    try std.testing.expectEqual(bounding_rect2, rect.transform(ts4).?);
}
