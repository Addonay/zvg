//! Port of tiny-skia/path/src/path_builder.rs. Not SkPathBuilder, but a
//! reimplementation of SkPath. Every method that stores points takes the
//! arena they go into.
const std = @import("std");
const Allocator = std.mem.Allocator;
const scalar = @import("scalar.zig");
const root = @import("root.zig");
const Point = root.Point;
const Rect = @import("rect.zig").Rect;
const path = @import("path.zig");
const Path = path.Path;
const PathVerb = path.PathVerb;
const path_geometry = @import("path_geometry.zig");

pub const PathDirection = enum { cw, ccw };

/// Collects verbs and points, then gives a `Path` with `finish`.
///
/// `default` is the zero value, which Rust's derived `Default` gives: it does
/// not require a move-to. Use `init` for `PathBuilder::new()`.
pub const PathBuilder = struct {
    verbs: std.ArrayList(PathVerb),
    points: std.ArrayList(Point),
    last_move_to_index: usize,
    move_to_required: bool,

    pub const default: PathBuilder = .{
        .verbs = .empty,
        .points = .empty,
        .last_move_to_index = 0,
        .move_to_required = false,
    };

    pub const init: PathBuilder = .{
        .verbs = .empty,
        .points = .empty,
        .last_move_to_index = 0,
        .move_to_required = true,
    };

    pub fn withCapacity(arena: Allocator, verbs_capacity: usize, points_capacity: usize) Allocator.Error!PathBuilder {
        var pb = PathBuilder.init;
        try pb.verbs.ensureTotalCapacity(arena, verbs_capacity);
        try pb.points.ensureTotalCapacity(arena, points_capacity);
        return pb;
    }

    pub fn fromRect(arena: Allocator, rect: Rect) Allocator.Error!Path {
        const verbs = try arena.dupe(PathVerb, &.{ .move, .line, .line, .line, .close });
        const points = try arena.dupe(Point, &.{
            Point.fromXy(rect.left, rect.top),
            Point.fromXy(rect.right, rect.top),
            Point.fromXy(rect.right, rect.bottom),
            Point.fromXy(rect.left, rect.bottom),
        });
        return .{
            .bounds = rect,
            .verbs = verbs,
            .points = points,
        };
    }

    pub fn fromCircle(arena: Allocator, cx: f32, cy: f32, radius: f32) Allocator.Error!?Path {
        var b = PathBuilder.init;
        try b.pushCircle(arena, cx, cy, radius);
        return b.finish(arena);
    }

    pub fn fromOval(arena: Allocator, oval: Rect) Allocator.Error!?Path {
        var b = PathBuilder.init;
        try b.pushOval(arena, oval);
        return b.finish(arena);
    }

    pub fn reserve(self: *PathBuilder, arena: Allocator, additional_verbs: usize, additional_points: usize) Allocator.Error!void {
        try self.verbs.ensureUnusedCapacity(arena, additional_verbs);
        try self.points.ensureUnusedCapacity(arena, additional_points);
    }

    pub fn len(self: *const PathBuilder) usize {
        return self.verbs.items.len;
    }

    pub fn isEmpty(self: *const PathBuilder) bool {
        return self.verbs.items.len == 0;
    }

    fn lastVerb(self: *const PathBuilder) ?PathVerb {
        const n = self.verbs.items.len;
        if (n == 0) return null;
        return self.verbs.items[n - 1];
    }

    pub fn moveTo(self: *PathBuilder, arena: Allocator, x: f32, y: f32) Allocator.Error!void {
        if (self.lastVerb()) |v| {
            if (v == .move) {
                const last_idx = self.points.items.len - 1;
                self.points.items[last_idx] = Point.fromXy(x, y);
                return;
            }
        }
        self.last_move_to_index = self.points.items.len;
        self.move_to_required = false;

        try self.verbs.append(arena, .move);
        try self.points.append(arena, Point.fromXy(x, y));
    }

    fn injectMoveToIfNeeded(self: *PathBuilder, arena: Allocator) Allocator.Error!void {
        if (self.move_to_required) {
            if (self.last_move_to_index < self.points.items.len) {
                const p = self.points.items[self.last_move_to_index];
                try self.moveTo(arena, p.x, p.y);
            } else {
                try self.moveTo(arena, 0.0, 0.0);
            }
        }
    }

    pub fn lineTo(self: *PathBuilder, arena: Allocator, x: f32, y: f32) Allocator.Error!void {
        try self.injectMoveToIfNeeded(arena);

        try self.verbs.append(arena, .line);
        try self.points.append(arena, Point.fromXy(x, y));
    }

    pub fn quadTo(self: *PathBuilder, arena: Allocator, x1: f32, y1: f32, x: f32, y: f32) Allocator.Error!void {
        try self.injectMoveToIfNeeded(arena);

        try self.verbs.append(arena, .quad);
        try self.points.append(arena, Point.fromXy(x1, y1));
        try self.points.append(arena, Point.fromXy(x, y));
    }

    pub fn quadToPt(self: *PathBuilder, arena: Allocator, p1: Point, p: Point) Allocator.Error!void {
        try self.quadTo(arena, p1.x, p1.y, p.x, p.y);
    }

    // We do not support conic segments, but Skia still relies on them from time to time.
    // This method will simply convert the input data into quad segments.
    pub fn conicTo(self: *PathBuilder, arena: Allocator, x1: f32, y1: f32, x: f32, y: f32, weight: f32) Allocator.Error!void {
        // Check for <= 0 or NaN with this test.
        if (!(weight > 0.0)) {
            try self.lineTo(arena, x, y);
        } else if (!std.math.isFinite(weight)) {
            try self.lineTo(arena, x1, y1);
            try self.lineTo(arena, x, y);
        } else if (weight == 1.0) {
            try self.quadTo(arena, x1, y1, x, y);
        } else {
            try self.injectMoveToIfNeeded(arena);

            const last = self.lastPoint().?;
            const quadder = path_geometry.AutoConicToQuads.compute(
                last,
                Point.fromXy(x1, y1),
                Point.fromXy(x, y),
                weight,
            );

            if (quadder) |q| {
                // Points are ordered as: 0 - 1 2 - 3 4 - 5 6 - ..
                // `count` is a number of pairs +1.
                var offset: usize = 1;
                for (0..q.len) |_| {
                    const pt1 = q.points[offset + 0];
                    const pt2 = q.points[offset + 1];
                    try self.quadTo(arena, pt1.x, pt1.y, pt2.x, pt2.y);
                    offset += 2;
                }
            }
        }
    }

    pub fn conicPointsTo(self: *PathBuilder, arena: Allocator, pt1: Point, pt2: Point, weight: f32) Allocator.Error!void {
        try self.conicTo(arena, pt1.x, pt1.y, pt2.x, pt2.y, weight);
    }

    pub fn cubicTo(self: *PathBuilder, arena: Allocator, x1: f32, y1: f32, x2: f32, y2: f32, x: f32, y: f32) Allocator.Error!void {
        try self.injectMoveToIfNeeded(arena);

        try self.verbs.append(arena, .cubic);
        try self.points.append(arena, Point.fromXy(x1, y1));
        try self.points.append(arena, Point.fromXy(x2, y2));
        try self.points.append(arena, Point.fromXy(x, y));
    }

    pub fn cubicToPt(self: *PathBuilder, arena: Allocator, p1: Point, p2: Point, p: Point) Allocator.Error!void {
        try self.cubicTo(arena, p1.x, p1.y, p2.x, p2.y, p.x, p.y);
    }

    pub fn close(self: *PathBuilder, arena: Allocator) Allocator.Error!void {
        // Don't add a close if it's the first verb or a repeat.
        if (self.verbs.items.len != 0) {
            if (self.lastVerb() != .close) {
                try self.verbs.append(arena, .close);
            }
        }

        self.move_to_required = true;
    }

    pub fn lastPoint(self: *const PathBuilder) ?Point {
        const n = self.points.items.len;
        if (n == 0) return null;
        return self.points.items[n - 1];
    }

    pub fn setLastPoint(self: *PathBuilder, arena: Allocator, pt: Point) Allocator.Error!void {
        const n = self.points.items.len;
        if (n > 0) {
            self.points.items[n - 1] = pt;
        } else {
            try self.moveTo(arena, pt.x, pt.y);
        }
    }

    pub fn isZeroLengthSincePoint(self: *const PathBuilder, start_pt_index: usize) bool {
        const count = self.points.items.len - start_pt_index;
        if (count < 2) {
            return true;
        }

        const first = self.points.items[start_pt_index];
        for (1..count) |i| {
            if (!first.eql(self.points.items[start_pt_index + i])) {
                return false;
            }
        }

        return true;
    }

    pub fn pushRect(self: *PathBuilder, arena: Allocator, rect: Rect) Allocator.Error!void {
        try self.moveTo(arena, rect.left, rect.top);
        try self.lineTo(arena, rect.right, rect.top);
        try self.lineTo(arena, rect.right, rect.bottom);
        try self.lineTo(arena, rect.left, rect.bottom);
        try self.close(arena);
    }

    pub fn pushOval(self: *PathBuilder, arena: Allocator, oval: Rect) Allocator.Error!void {
        const cx = scalar.half(oval.left) + scalar.half(oval.right);
        const cy = scalar.half(oval.top) + scalar.half(oval.bottom);

        const oval_points = [4]Point{
            Point.fromXy(cx, oval.bottom),
            Point.fromXy(oval.left, cy),
            Point.fromXy(cx, oval.top),
            Point.fromXy(oval.right, cy),
        };

        const rect_points = [4]Point{
            Point.fromXy(oval.right, oval.bottom),
            Point.fromXy(oval.left, oval.bottom),
            Point.fromXy(oval.left, oval.top),
            Point.fromXy(oval.right, oval.top),
        };

        const weight = scalar.SCALAR_ROOT_2_OVER_2;

        try self.moveTo(arena, oval_points[3].x, oval_points[3].y);
        for (rect_points, oval_points) |p1, p2| {
            try self.conicPointsTo(arena, p1, p2, weight);
        }
        try self.close(arena);
    }

    pub fn pushCircle(self: *PathBuilder, arena: Allocator, x: f32, y: f32, r: f32) Allocator.Error!void {
        if (Rect.fromXywh(x - r, y - r, r + r, r + r)) |rect| {
            try self.pushOval(arena, rect);
        }
    }

    pub fn pushPath(self: *PathBuilder, arena: Allocator, other: *const Path) Allocator.Error!void {
        self.last_move_to_index = self.points.items.len;
        try self.verbs.appendSlice(arena, other.verbs);
        try self.points.appendSlice(arena, other.points);
    }

    pub fn pushPathBuilder(self: *PathBuilder, arena: Allocator, other: *const PathBuilder) Allocator.Error!void {
        if (other.isEmpty()) {
            return;
        }

        if (self.last_move_to_index != 0) {
            self.last_move_to_index = self.points.items.len + other.last_move_to_index;
        }

        try self.verbs.appendSlice(arena, other.verbs.items);
        try self.points.appendSlice(arena, other.points.items);
    }

    pub fn reversePathTo(self: *PathBuilder, arena: Allocator, other: *const PathBuilder) Allocator.Error!void {
        if (other.isEmpty()) {
            return;
        }

        std.debug.assert(other.verbs.items[0] == .move);

        var points_offset = other.points.items.len - 1;
        var i = other.verbs.items.len;
        while (i > 0) {
            i -= 1;
            switch (other.verbs.items[i]) {
                .move => {
                    // If the path has multiple contours, stop after reversing the last.
                    break;
                },
                .line => {
                    // We're moving one point back manually, to prevent points_offset overflow.
                    const pt = other.points.items[points_offset - 1];
                    points_offset -= 1;
                    try self.lineTo(arena, pt.x, pt.y);
                },
                .quad => {
                    const pt1 = other.points.items[points_offset - 1];
                    const pt2 = other.points.items[points_offset - 2];
                    points_offset -= 2;
                    try self.quadTo(arena, pt1.x, pt1.y, pt2.x, pt2.y);
                },
                .cubic => {
                    const pt1 = other.points.items[points_offset - 1];
                    const pt2 = other.points.items[points_offset - 2];
                    const pt3 = other.points.items[points_offset - 3];
                    points_offset -= 3;
                    try self.cubicTo(arena, pt1.x, pt1.y, pt2.x, pt2.y, pt3.x, pt3.y);
                },
                .close => {},
            }
        }
    }

    pub fn clear(self: *PathBuilder) void {
        self.verbs.clearRetainingCapacity();
        self.points.clearRetainingCapacity();
        self.last_move_to_index = 0;
        self.move_to_required = true;
    }

    /// Returns the path, or null when the builder has no segments, only a
    /// move-to, or points that give no bounds. Nothing is allocated, so the
    /// arena is not used.
    pub fn finish(self: PathBuilder, arena: Allocator) Allocator.Error!?Path {
        _ = arena;
        if (self.isEmpty()) {
            return null;
        }

        // Just a move to? Bail.
        if (self.verbs.items.len == 1) {
            return null;
        }

        const bounds = Rect.fromPoints(self.points.items) orelse return null;
        return .{
            .bounds = bounds,
            .verbs = self.verbs.items,
            .points = self.points.items,
        };
    }
};
