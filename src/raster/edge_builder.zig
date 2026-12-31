//! Port of tiny-skia/src/edge_builder.rs. Turns a path into the list of
//! edges the scan converter walks, clipping and chopping curves on the way.
//!
//! Skia returns a linked list here; the Rust port mimics it with a Vec, and so
//! does this one, in the arena.

const std = @import("std");
const log = std.log.scoped(.zvg);
const Allocator = std.mem.Allocator;

const tiny_path = @import("../path/root.zig");
const Path = tiny_path.Path;
const Point = tiny_path.Point;
const PathVerb = tiny_path.PathVerb;

const edge_mod = @import("edge.zig");
const Edge = edge_mod.Edge;
const LineEdge = edge_mod.LineEdge;
const QuadraticEdge = edge_mod.QuadraticEdge;
const CubicEdge = edge_mod.CubicEdge;

const edge_clipper = @import("edge_clipper.zig");
const EdgeClipperIter = edge_clipper.EdgeClipperIter;
const geom = @import("geom.zig");
const ScreenIntRect = geom.ScreenIntRect;
const path_geometry = @import("path_geometry.zig");

const Combine = enum {
    no,
    partial,
    total,
};

pub const ShiftedIntRect = struct {
    shifted: ScreenIntRect,
    shift: i32,

    pub fn init(rect: ScreenIntRect, shift: i32) ?ShiftedIntRect {
        const sh: u5 = @intCast(shift);
        const shifted = ScreenIntRect.fromXywh(
            rect.x << sh,
            rect.y << sh,
            rect.width << sh,
            rect.height << sh,
        ) orelse return null;
        return ShiftedIntRect{ .shifted = shifted, .shift = shift };
    }

    pub fn recover(self: ShiftedIntRect) ScreenIntRect {
        const sh: u5 = @intCast(self.shift);
        return ScreenIntRect.fromXywh(
            self.shifted.x >> sh,
            self.shifted.y >> sh,
            self.shifted.width >> sh,
            self.shifted.height >> sh,
        ).?; // cannot fail, because the original rect was valid
    }
};

pub const BasicEdgeBuilder = struct {
    edges: std.ArrayList(Edge),
    clip_shift: i32,

    pub fn init(arena: Allocator, clip_shift: i32) Allocator.Error!BasicEdgeBuilder {
        return BasicEdgeBuilder{
            .edges = try std.ArrayList(Edge).initCapacity(arena, 10),
            .clip_shift = clip_shift,
        };
    }

    // Skia returns a linked list here, but it's a nightmare to use in Rust,
    // so we're mimicking it with Vec.
    pub fn buildEdges(
        arena: Allocator,
        p: *const Path,
        clip: ?*const ShiftedIntRect,
        clip_shift: i32,
    ) Allocator.Error!?std.ArrayList(Edge) {
        // If we're convex, then we need both edges, even if the right edge is past the clip.
        // let can_cull_to_the_right = !path.isConvex();
        const can_cull_to_the_right = false; // TODO: this

        var builder = try BasicEdgeBuilder.init(arena, clip_shift);
        // Reserve both sentinel slots up front. The scan converter sorts
        // and links the interior in place without duplicating the edges.
        try builder.edges.ensureTotalCapacity(arena, @min(1024, p.verbs.len) + 2);
        builder.edges.appendAssumeCapacity(undefined);
        if (!try builder.build(arena, p, clip, can_cull_to_the_right)) {
            log.warn("infinite or NaN segments detected during edges building", .{});
            return null;
        }

        if (builder.edges.items.len < 3) {
            return null;
        }

        return builder.edges;
    }

    // TODO: build_poly
    pub fn build(
        self: *BasicEdgeBuilder,
        arena: Allocator,
        p: *const Path,
        clip: ?*const ShiftedIntRect,
        can_cull_to_the_right: bool,
    ) Allocator.Error!bool {
        if (clip) |c| {
            const clip_rect = c.recover().toRect();
            var clip_iter = EdgeClipperIter.init(p, clip_rect, can_cull_to_the_right);
            while (clip_iter.next()) |edges| {
                for (edges.slice()) |edge| {
                    switch (edge) {
                        .line_to => |pts| {
                            if (!pts[0].isFinite() or !pts[1].isFinite()) {
                                return false;
                            }

                            try self.pushLine(arena, &[2]Point{ pts[0], pts[1] });
                        },
                        .quad_to => |pts| {
                            if (!pts[0].isFinite() or !pts[1].isFinite() or !pts[2].isFinite()) {
                                return false;
                            }

                            try self.pushQuad(arena, &[3]Point{ pts[0], pts[1], pts[2] });
                        },
                        .cubic_to => |pts| {
                            if (!pts[0].isFinite() or
                                !pts[1].isFinite() or
                                !pts[2].isFinite() or
                                !pts[3].isFinite())
                            {
                                return false;
                            }

                            try self.pushCubic(arena, &[4]Point{ pts[0], pts[1], pts[2], pts[3] });
                        },
                    }
                }
            }
        } else {
            var it = edgeIter(p);
            while (it.next()) |edge| {
                switch (edge) {
                    .line_to => |pts| {
                        try self.pushLine(arena, &[2]Point{ pts[0], pts[1] });
                    },
                    .quad_to => |pts| {
                        const points = [3]Point{ pts[0], pts[1], pts[2] };
                        var mono_x: [5]Point = @splat(Point.zero);
                        const n = path_geometry.chopQuadAtYExtrema(&points, &mono_x);
                        for (0..n + 1) |i| {
                            try self.pushQuad(arena, mono_x[i * 2 ..]);
                        }
                    },
                    .cubic_to => |pts| {
                        const points = [4]Point{ pts[0], pts[1], pts[2], pts[3] };
                        var mono_y: [10]Point = @splat(Point.zero);
                        const n = path_geometry.chopCubicAtYExtrema(&points, &mono_y);
                        for (0..n + 1) |i| {
                            try self.pushCubic(arena, mono_y[i * 3 ..]);
                        }
                    },
                }
            }
        }

        return true;
    }

    fn pushLine(self: *BasicEdgeBuilder, arena: Allocator, points: *const [2]Point) Allocator.Error!void {
        if (LineEdge.init(points[0], points[1], self.clip_shift)) |edge_val| {
            var edge = edge_val;
            const combine: Combine = blk: {
                if (edge.isVertical() and self.edges.items.len > 1) {
                    const last = &self.edges.items[self.edges.items.len - 1];
                    switch (last.*) {
                        .line => |*last_line| break :blk combineVertical(&edge, last_line),
                        else => break :blk .no,
                    }
                } else {
                    break :blk .no;
                }
            };

            switch (combine) {
                .total => {
                    _ = self.edges.pop();
                },
                .partial => {},
                .no => try self.edges.append(arena, Edge{ .line = edge }),
            }
        }
    }

    fn pushQuad(self: *BasicEdgeBuilder, arena: Allocator, points: []const Point) Allocator.Error!void {
        if (QuadraticEdge.init(points, self.clip_shift)) |edge| {
            try self.edges.append(arena, Edge{ .quadratic = edge });
        }
    }

    fn pushCubic(self: *BasicEdgeBuilder, arena: Allocator, points: []const Point) Allocator.Error!void {
        if (CubicEdge.init(points, self.clip_shift)) |edge| {
            try self.edges.append(arena, Edge{ .cubic = edge });
        }
    }
};

fn combineVertical(edge: *const LineEdge, last: *LineEdge) Combine {
    if (last.dx != 0 or edge.x != last.x) {
        return .no;
    }

    if (edge.winding == last.winding) {
        if (edge.last_y + 1 == last.first_y) {
            last.first_y = edge.first_y;
            return .partial;
        } else if (edge.first_y == last.last_y + 1) {
            last.last_y = edge.last_y;
            return .partial;
        } else {
            return .no;
        }
    }

    if (edge.first_y == last.first_y) {
        if (edge.last_y == last.last_y) {
            return .total;
        } else if (edge.last_y < last.last_y) {
            last.first_y = edge.last_y + 1;
            return .partial;
        } else {
            last.first_y = last.last_y + 1;
            last.last_y = edge.last_y;
            last.winding = edge.winding;
            return .partial;
        }
    }

    if (edge.last_y == last.last_y) {
        if (edge.first_y > last.first_y) {
            last.last_y = edge.first_y - 1;
        } else {
            last.last_y = last.first_y - 1;
            last.first_y = edge.first_y;
            last.winding = edge.winding;
        }

        return .partial;
    }

    return .no;
}

pub fn edgeIter(p: *const Path) PathEdgeIter {
    return PathEdgeIter{
        .path = p,
        .verb_index = 0,
        .points_index = 0,
        .move_to = Point.zero,
        .needs_close_line = false,
    };
}

pub const PathEdge = union(enum) {
    line_to: [2]Point,
    quad_to: [3]Point,
    cubic_to: [4]Point,
};

/// Lightweight variant of PathIter that only returns segments (e.g. lines/quads).
///
/// Does not return Move or Close. Always "auto-closes" each contour.
pub const PathEdgeIter = struct {
    path: *const Path,
    verb_index: usize,
    points_index: usize,
    move_to: Point,
    needs_close_line: bool,

    fn closeLine(self: *PathEdgeIter) ?PathEdge {
        self.needs_close_line = false;

        const edge = PathEdge{ .line_to = .{ self.path.points[self.points_index - 1], self.move_to } };
        return edge;
    }

    pub fn next(self: *PathEdgeIter) ?PathEdge {
        if (self.verb_index < self.path.verbs.len) {
            const verb = self.path.verbs[self.verb_index];
            self.verb_index += 1;

            switch (verb) {
                .move => {
                    if (self.needs_close_line) {
                        const res = self.closeLine();
                        self.move_to = self.path.points[self.points_index];
                        self.points_index += 1;
                        return res;
                    }

                    self.move_to = self.path.points[self.points_index];
                    self.points_index += 1;
                    return self.next();
                },
                .close => {
                    if (self.needs_close_line) {
                        return self.closeLine();
                    }

                    return self.next();
                },
                else => {
                    // Actual edge.
                    self.needs_close_line = true;

                    const edge: PathEdge = switch (verb) {
                        .line => blk: {
                            const e = PathEdge{ .line_to = .{
                                self.path.points[self.points_index - 1],
                                self.path.points[self.points_index + 0],
                            } };
                            self.points_index += 1;
                            break :blk e;
                        },
                        .quad => blk: {
                            const e = PathEdge{ .quad_to = .{
                                self.path.points[self.points_index - 1],
                                self.path.points[self.points_index + 0],
                                self.path.points[self.points_index + 1],
                            } };
                            self.points_index += 2;
                            break :blk e;
                        },
                        .cubic => blk: {
                            const e = PathEdge{ .cubic_to = .{
                                self.path.points[self.points_index - 1],
                                self.path.points[self.points_index + 0],
                                self.path.points[self.points_index + 1],
                                self.path.points[self.points_index + 2],
                            } };
                            self.points_index += 3;
                            break :blk e;
                        },
                        .move, .close => unreachable,
                    };

                    return edge;
                },
            }
        } else if (self.needs_close_line) {
            return self.closeLine();
        } else {
            return null;
        }
    }
};
