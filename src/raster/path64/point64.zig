//! Port of tiny-skia/src/path64/point64.rs.

const path = @import("../../path/root.zig");

pub const SearchAxis = enum {
    x,
    y,
};

pub const Point64 = struct {
    x: f64,
    y: f64,

    pub const zero: Point64 = .{ .x = 0.0, .y = 0.0 };

    pub fn fromXy(x: f64, y: f64) Point64 {
        return .{ .x = x, .y = y };
    }

    pub fn fromPoint(p: path.Point) Point64 {
        return .{
            .x = @as(f64, p.x),
            .y = @as(f64, p.y),
        };
    }

    pub fn toPoint(self: Point64) path.Point {
        return path.Point.fromXy(@floatCast(self.x), @floatCast(self.y));
    }

    pub fn axisCoord(self: Point64, axis: SearchAxis) f64 {
        return switch (axis) {
            .x => self.x,
            .y => self.y,
        };
    }
};
