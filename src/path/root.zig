//! Port of tiny-skia/path/src/lib.rs: a Bezier path, its builder, the
//! stroker and the dasher, and the geometry types they use.
//!
//! Everything a path allocates goes into the arena the caller passes in.
const std = @import("std");

pub const scalar = @import("scalar.zig");
pub const path_geometry = @import("path_geometry.zig");
pub const path_builder = @import("path_builder.zig");

pub const SCALAR_MAX = scalar.SCALAR_MAX;
pub const SCALAR_NEARLY_ZERO = scalar.SCALAR_NEARLY_ZERO;
pub const SCALAR_ROOT_2_OVER_2 = scalar.SCALAR_ROOT_2_OVER_2;
pub const FLOAT_PI = scalar.FLOAT_PI;

pub const Rect = @import("rect.zig").Rect;
pub const NonZeroRect = @import("rect.zig").NonZeroRect;
pub const IntRect = @import("rect.zig").IntRect;
pub const Size = @import("size.zig").Size;
pub const IntSize = @import("size.zig").IntSize;
pub const Transform = @import("transform.zig").Transform;
pub const Path = @import("path.zig").Path;
pub const PathVerb = @import("path.zig").PathVerb;
pub const PathSegment = @import("path.zig").PathSegment;
pub const PathSegmentsIter = @import("path.zig").PathSegmentsIter;
pub const PathBuilder = @import("path_builder.zig").PathBuilder;
pub const PathDirection = @import("path_builder.zig").PathDirection;

pub const Stroke = @import("stroker.zig").Stroke;
pub const LineCap = @import("stroker.zig").LineCap;
pub const LineJoin = @import("stroker.zig").LineJoin;
pub const PathStroker = @import("stroker.zig").PathStroker;
pub const StrokeDash = @import("dash.zig").StrokeDash;
pub const dashPath = @import("dash.zig").dashPath;

/// A point. Does not guarantee to be finite.
pub const Point = struct {
    x: f32,
    y: f32,

    pub const zero: Point = .{ .x = 0.0, .y = 0.0 };

    /// Creates a new `Point`.
    pub fn fromXy(x: f32, y: f32) Point {
        return .{ .x = x, .y = y };
    }

    /// Creates a new `Point` from `f32x2`.
    pub fn fromF32x2(r: scalar.f32x2) Point {
        return fromXy(r[0], r[1]);
    }

    /// Converts a `Point` into a `f32x2`.
    pub fn toF32x2(self: Point) scalar.f32x2 {
        return .{ self.x, self.y };
    }

    /// Returns true if x and y are both zero.
    pub fn isZero(self: Point) bool {
        return self.x == 0.0 and self.y == 0.0;
    }

    /// Returns true if both x and y are measurable values.
    pub fn isFinite(self: Point) bool {
        return std.math.isFinite(self.x * self.y);
    }

    /// Field-wise equality, `==` in Rust.
    pub fn eql(self: Point, other: Point) bool {
        return self.x == other.x and self.y == other.y;
    }

    /// Checks that two `Point`s are almost equal.
    pub fn almostEqual(self: Point, other: Point) bool {
        return !self.sub(other).canNormalize();
    }

    /// Checks that two `Point`s are almost equal using the specified tolerance.
    pub fn equalsWithinTolerance(self: Point, other: Point, tolerance: f32) bool {
        return scalar.isNearlyZeroWithinTolerance(self.x - other.x, tolerance) and
            scalar.isNearlyZeroWithinTolerance(self.y - other.y, tolerance);
    }

    /// Scales (x, y) so that length() returns one, keeping the ratio of x to y.
    /// Returns false and sets the vector to zero if the length is nearly zero.
    pub fn normalize(self: *Point) bool {
        return self.setLengthFrom(self.x, self.y, 1.0);
    }

    /// Sets the vector to (x, y) scaled so that length() returns one.
    pub fn setNormalize(self: *Point, x: f32, y: f32) bool {
        return self.setLengthFrom(x, y, 1.0);
    }

    pub fn canNormalize(self: Point) bool {
        return std.math.isFinite(self.x) and std.math.isFinite(self.y) and (self.x != 0.0 or self.y != 0.0);
    }

    /// Returns the Euclidean distance from origin.
    pub fn length(self: Point) f32 {
        const mag2 = self.x * self.x + self.y * self.y;
        if (std.math.isFinite(mag2)) {
            return @sqrt(mag2);
        } else {
            const xx: f64 = self.x;
            const yy: f64 = self.y;
            return @floatCast(@sqrt(xx * xx + yy * yy));
        }
    }

    /// Scales the vector so that length() returns `length`, if possible.
    pub fn setLength(self: *Point, length_value: f32) bool {
        return self.setLengthFrom(self.x, self.y, length_value);
    }

    /// Sets the vector to (x, y) scaled to `length`, if possible.
    pub fn setLengthFrom(self: *Point, x: f32, y: f32, length_value: f32) bool {
        var none: ?f32 = null;
        return setPointLength(self, x, y, length_value, &none);
    }

    /// Returns the Euclidean distance to `other`.
    pub fn distance(self: Point, other: Point) f32 {
        return self.sub(other).length();
    }

    /// Returns the dot product of two points.
    pub fn dot(self: Point, other: Point) f32 {
        return self.x * other.x + self.y * other.y;
    }

    /// Returns the z component of the cross product.
    pub fn cross(self: Point, other: Point) f32 {
        return self.x * other.y - self.y * other.x;
    }

    pub fn distanceToSqd(self: Point, pt: Point) f32 {
        const dx = self.x - pt.x;
        const dy = self.y - pt.y;
        return dx * dx + dy * dy;
    }

    pub fn lengthSqd(self: Point) f32 {
        return self.dot(self);
    }

    /// Scales the point in place by `scale`.
    pub fn scale(self: *Point, scale_value: f32) void {
        self.x *= scale_value;
        self.y *= scale_value;
    }

    pub fn scaled(self: Point, scale_value: f32) Point {
        return fromXy(self.x * scale_value, self.y * scale_value);
    }

    pub fn swapCoords(self: *Point) void {
        const tmp = self.x;
        self.x = self.y;
        self.y = tmp;
    }

    pub fn rotateCw(self: *Point) void {
        self.swapCoords();
        self.x = -self.x;
    }

    pub fn rotateCcw(self: *Point) void {
        self.swapCoords();
        self.y = -self.y;
    }

    pub fn neg(self: Point) Point {
        return .{ .x = -self.x, .y = -self.y };
    }

    pub fn add(self: Point, other: Point) Point {
        return fromXy(self.x + other.x, self.y + other.y);
    }

    pub fn addAssign(self: *Point, other: Point) void {
        self.x += other.x;
        self.y += other.y;
    }

    pub fn sub(self: Point, other: Point) Point {
        return fromXy(self.x - other.x, self.y - other.y);
    }

    pub fn subAssign(self: *Point, other: Point) void {
        self.x -= other.x;
        self.y -= other.y;
    }

    pub fn mul(self: Point, other: Point) Point {
        return fromXy(self.x * other.x, self.y * other.y);
    }

    pub fn mulAssign(self: *Point, other: Point) void {
        self.x *= other.x;
        self.y *= other.y;
    }
};

/// Writes (x, y) scaled to `length` into `pt`. Returns false, and sets
/// `pt` to zero, when the result is not finite or zero.
fn setPointLength(pt: *Point, x_in: f32, y_in: f32, length_value: f32, orig_length: *?f32) bool {
    var x = x_in;
    var y = y_in;

    // Our mag2 step may overflow, so compute again using doubles.
    const xx: f64 = x;
    const yy: f64 = y;
    const dmag = @sqrt(xx * xx + yy * yy);
    const dscale: f64 = @as(f64, length_value) / dmag;
    x *= @as(f32, @floatCast(dscale));
    y *= @as(f32, @floatCast(dscale));

    // Check if we're not finite, or we're zero-length.
    if (!std.math.isFinite(x) or !std.math.isFinite(y) or (x == 0.0 and y == 0.0)) {
        pt.* = Point.zero;
        return false;
    }

    var mag: f32 = 0.0;
    if (orig_length.* != null) {
        mag = @floatCast(dmag);
    }
    pt.* = Point.fromXy(x, y);
    if (orig_length.* != null) {
        orig_length.* = mag;
    }
    return true;
}

test "Point basics" {
    const p = Point.fromXy(3.0, 4.0);
    try std.testing.expectEqual(@as(f32, 5.0), p.length());
    try std.testing.expect(p.eql(.{ .x = 3.0, .y = 4.0 }));
    var q = Point.fromXy(3.0, 4.0);
    try std.testing.expect(q.normalize());
    try std.testing.expectApproxEqAbs(@as(f32, 0.6), q.x, 1e-6);
}
