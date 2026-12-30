//! Port of tiny-skia/path/src/path.rs: an immutable Bezier path, its
//! segments iterator, and the path methods that live in the stroker and dasher.
const std = @import("std");
const Allocator = std.mem.Allocator;
const scalar = @import("scalar.zig");
const root = @import("root.zig");
const Point = root.Point;
const Rect = @import("rect.zig").Rect;
const Transform = @import("transform.zig").Transform;
const path_builder = @import("path_builder.zig");
const PathBuilder = path_builder.PathBuilder;
const path_geometry = @import("path_geometry.zig");
const stroker = @import("stroker.zig");
const dash_mod = @import("dash.zig");

pub const PathVerb = enum {
    move,
    line,
    quad,
    cubic,
    close,
};

/// A path. The slices live in the arena the path was built in.
pub const Path = struct {
    verbs: []const PathVerb,
    points: []const Point,
    bounds: Rect,

    pub fn len(self: *const Path) usize {
        return self.verbs.len;
    }

    pub fn isEmpty(self: *const Path) bool {
        return self.verbs.len == 0;
    }

    pub fn computeTightBounds(self: *const Path) ?Rect {
        // Big enough to hold worst-case curve type (cubic) extremas + 1.
        var extremas = std.mem.zeroes([5]Point);

        var min = self.points[0];
        var max = self.points[0];

        var iter = self.segments();
        var last_point = Point.zero;
        while (iter.next()) |segment| {
            var count: usize = 0;
            switch (segment) {
                .move_to => |p| {
                    extremas[0] = p;
                    count = 1;
                },
                .line_to => |p| {
                    extremas[0] = p;
                    count = 1;
                },
                .quad_to => |pts| {
                    count = computeQuadExtremas(last_point, pts[0], pts[1], &extremas);
                },
                .cubic_to => |pts| {
                    count = computeCubicExtremas(last_point, pts[0], pts[1], pts[2], &extremas);
                },
                .close => {},
            }

            last_point = iter.last_point;

            for (extremas[0..count]) |tmp| {
                min.x = scalar.stdMin(min.x, tmp.x);
                min.y = scalar.stdMin(min.y, tmp.y);
                max.x = scalar.stdMax(max.x, tmp.x);
                max.y = scalar.stdMax(max.y, tmp.y);
            }
        }

        return Rect.fromLtrb(min.x, min.y, max.x, max.y);
    }

    /// Returns a transformed copy of the path. Identity returns the path as it is.
    pub fn transform(self: *const Path, arena: Allocator, ts: Transform) Allocator.Error!?Path {
        if (ts.isIdentity()) {
            return self.*;
        }

        const points = try arena.dupe(Point, self.points);
        ts.mapPoints(points);

        // Update bounds.
        const bounds = Rect.fromPoints(points) orelse return null;
        return .{ .verbs = self.verbs, .points = points, .bounds = bounds };
    }

    pub fn segments(self: *const Path) PathSegmentsIter {
        return .{
            .path = self,
            .verb_index = 0,
            .points_index = 0,
            .is_auto_close = false,
            .last_move_to = Point.zero,
            .last_point = Point.zero,
        };
    }

    /// Turns the path back into a builder, keeping nothing.
    pub fn clear(self: Path) PathBuilder {
        _ = self;
        return .{
            .verbs = .empty,
            .points = .empty,
            .last_move_to_index = 0,
            .move_to_required = true,
        };
    }

    /// Returns a stroked path. `res_scale` comes from
    /// `PathStroker.computeResolutionScale`.
    pub fn stroke(self: *const Path, arena: Allocator, stroke_value: stroker.Stroke, res_scale: f32) Allocator.Error!?Path {
        var s = stroker.PathStroker.init;
        return s.stroke(arena, self, stroke_value, res_scale);
    }

    /// Converts the path into a dashed one. `res_scale` comes from
    /// `PathStroker.computeResolutionScale`.
    pub fn dash(self: *const Path, arena: Allocator, stroke_dash: dash_mod.StrokeDash, res_scale: f32) Allocator.Error!?Path {
        return dash_mod.dashPath(arena, self, stroke_dash, res_scale);
    }
};

fn computeQuadExtremas(p0: Point, p1: Point, p2: Point, extremas: *[5]Point) usize {
    const src = [3]Point{ p0, p1, p2 };

    var extrema_idx: usize = 0;

    if (path_geometry.findQuadExtrema(p0.x, p1.x, p2.x)) |t| {
        extremas[extrema_idx] = path_geometry.evalQuadAt(&src, t);
        extrema_idx += 1;
    }

    if (path_geometry.findQuadExtrema(p0.y, p1.y, p2.y)) |t| {
        extremas[extrema_idx] = path_geometry.evalQuadAt(&src, t);
        extrema_idx += 1;
    }

    extremas[extrema_idx] = p2;
    return extrema_idx + 1;
}

fn computeCubicExtremas(p0: Point, p1: Point, p2: Point, p3: Point, extremas: *[5]Point) usize {
    var ts0 = path_geometry.newTValues();
    var ts1 = path_geometry.newTValues();

    const n0 = path_geometry.findCubicExtrema(p0.x, p1.x, p2.x, p3.x, &ts0);
    const n1 = path_geometry.findCubicExtrema(p0.y, p1.y, p2.y, p3.y, &ts1);

    const total_len = n0 + n1;
    std.debug.assert(total_len <= 4);

    const src = [4]Point{ p0, p1, p2, p3 };

    var extrema_idx: usize = 0;
    for (ts0[0..n0]) |t| {
        extremas[extrema_idx] = path_geometry.evalCubicPosAt(&src, t);
        extrema_idx += 1;
    }

    for (ts1[0..n1]) |t| {
        extremas[extrema_idx] = path_geometry.evalCubicPosAt(&src, t);
        extrema_idx += 1;
    }

    extremas[total_len] = p3;
    return total_len + 1;
}

pub const PathSegment = union(enum) {
    move_to: Point,
    line_to: Point,
    quad_to: struct { Point, Point },
    cubic_to: struct { Point, Point, Point },
    close,
};

pub const PathSegmentsIter = struct {
    path: *const Path,
    verb_index: usize,
    points_index: usize,
    is_auto_close: bool,
    last_move_to: Point,
    last_point: Point,

    pub fn setAutoClose(self: *PathSegmentsIter, flag: bool) void {
        self.is_auto_close = flag;
    }

    fn autoClose(self: *PathSegmentsIter) PathSegment {
        if (self.is_auto_close and !self.last_point.eql(self.last_move_to)) {
            self.verb_index -= 1;
            return .{ .line_to = self.last_move_to };
        } else {
            return .close;
        }
    }

    pub fn hasValidTangent(self: PathSegmentsIter) bool {
        var iter = self;
        while (iter.next()) |segment| {
            switch (segment) {
                .move_to => {
                    return false;
                },
                .line_to => |p| {
                    if (iter.last_point.eql(p)) {
                        continue;
                    }
                    return true;
                },
                .quad_to => |pts| {
                    if (iter.last_point.eql(pts[0]) and iter.last_point.eql(pts[1])) {
                        continue;
                    }
                    return true;
                },
                .cubic_to => |pts| {
                    if (iter.last_point.eql(pts[0]) and iter.last_point.eql(pts[1]) and iter.last_point.eql(pts[2])) {
                        continue;
                    }
                    return true;
                },
                .close => {
                    return false;
                },
            }
        }
        return false;
    }

    pub fn currVerb(self: *const PathSegmentsIter) PathVerb {
        return self.path.verbs[self.verb_index - 1];
    }

    pub fn nextVerb(self: *const PathSegmentsIter) ?PathVerb {
        if (self.verb_index < self.path.verbs.len) {
            return self.path.verbs[self.verb_index];
        }
        return null;
    }

    pub fn next(self: *PathSegmentsIter) ?PathSegment {
        if (self.verb_index < self.path.verbs.len) {
            const verb = self.path.verbs[self.verb_index];
            self.verb_index += 1;

            switch (verb) {
                .move => {
                    self.points_index += 1;
                    self.last_move_to = self.path.points[self.points_index - 1];
                    self.last_point = self.last_move_to;
                    return .{ .move_to = self.last_move_to };
                },
                .line => {
                    self.points_index += 1;
                    self.last_point = self.path.points[self.points_index - 1];
                    return .{ .line_to = self.last_point };
                },
                .quad => {
                    self.points_index += 2;
                    self.last_point = self.path.points[self.points_index - 1];
                    return .{ .quad_to = .{ self.path.points[self.points_index - 2], self.last_point } };
                },
                .cubic => {
                    self.points_index += 3;
                    self.last_point = self.path.points[self.points_index - 1];
                    return .{ .cubic_to = .{
                        self.path.points[self.points_index - 3],
                        self.path.points[self.points_index - 2],
                        self.last_point,
                    } };
                },
                .close => {
                    const seg = self.autoClose();
                    self.last_point = self.last_move_to;
                    return seg;
                },
            }
        } else {
            return null;
        }
    }
};
