//! Port of tiny-skia/src/edge_clipper.rs: clips each path segment to the clip
//! rect, chopping curves at their extrema first, and yields the clipped edges.

const std = @import("std");
const tiny_path = @import("../path/root.zig");
const Point = tiny_path.Point;
const Rect = tiny_path.Rect;
const Path = tiny_path.Path;
const scalar = tiny_path.scalar;
const pg = tiny_path.path_geometry;

const edge_builder = @import("edge_builder.zig");
const PathEdge = edge_builder.PathEdge;
const PathEdgeIter = edge_builder.PathEdgeIter;
const edgeIter = edge_builder.edgeIter;
const line_clipper = @import("line_clipper.zig");
const path_geometry = @import("path_geometry.zig");

/// A cubic is split into up to 9 pieces, and each can become a line, a cubic
/// and a line. (tiny-skia has room for 18, and panics on some huge curves.)
const MAX_VERBS: usize = 27;

/// A fixed-capacity list of clipped edges (Rust's `ArrayVec<PathEdge>`).
pub const ClippedEdges = struct {
    buf: [MAX_VERBS]PathEdge = undefined,
    len: usize = 0,

    pub fn push(self: *ClippedEdges, edge: PathEdge) void {
        self.buf[self.len] = edge;
        self.len += 1;
    }

    pub fn slice(self: *const ClippedEdges) []const PathEdge {
        return self.buf[0..self.len];
    }

    pub fn isEmpty(self: *const ClippedEdges) bool {
        return self.len == 0;
    }
};

pub const EdgeClipper = struct {
    clip: Rect,
    can_cull_to_the_right: bool,
    edges: ClippedEdges,

    pub fn init(clip: Rect, can_cull_to_the_right: bool) EdgeClipper {
        return EdgeClipper{
            .clip = clip,
            .can_cull_to_the_right = can_cull_to_the_right,
            .edges = .{},
        };
    }

    pub fn clipLine(self: *EdgeClipper, p0: Point, p1: Point) ?ClippedEdges {
        var points_buf: [line_clipper.MAX_POINTS]Point = @splat(Point.zero);
        const src = [2]Point{ p0, p1 };
        const points = line_clipper.clip(
            &src,
            &self.clip,
            self.can_cull_to_the_right,
            &points_buf,
        );
        if (points.len != 0) {
            for (0..points.len - 1) |i| {
                self.pushLine(points[i], points[i + 1]);
            }
        }

        if (self.edges.isEmpty()) {
            return null;
        } else {
            return self.edges;
        }
    }

    fn pushLine(self: *EdgeClipper, p0: Point, p1: Point) void {
        self.edges.push(PathEdge{ .line_to = .{ p0, p1 } });
    }

    fn pushVline(self: *EdgeClipper, x: f32, y0_in: f32, y1_in: f32, reverse: bool) void {
        var y0 = y0_in;
        var y1 = y1_in;
        if (reverse) {
            std.mem.swap(f32, &y0, &y1);
        }

        self.edges.push(PathEdge{ .line_to = .{
            Point.fromXy(x, y0),
            Point.fromXy(x, y1),
        } });
    }

    pub fn clipQuad(self: *EdgeClipper, p0: Point, p1: Point, p2: Point) ?ClippedEdges {
        const pts = [3]Point{ p0, p1, p2 };
        const bounds = Rect.fromPoints(&pts) orelse return null;

        if (!quickReject(&bounds, &self.clip)) {
            var mono_y: [5]Point = @splat(Point.zero);
            const count_y = path_geometry.chopQuadAtYExtrema(&pts, &mono_y);
            for (0..count_y + 1) |y| {
                var mono_x: [5]Point = @splat(Point.zero);
                const y_points: [3]Point = mono_y[y * 2 ..][0..3].*;
                const count_x = path_geometry.chopQuadAtXExtrema(&y_points, &mono_x);
                for (0..count_x + 1) |x| {
                    const x_points: [3]Point = mono_x[x * 2 ..][0..3].*;
                    self.clipMonoQuad(&x_points);
                }
            }
        }

        if (self.edges.isEmpty()) {
            return null;
        } else {
            return self.edges;
        }
    }

    fn clipMonoQuad(self: *EdgeClipper, src: *const [3]Point) void {
        var pts: [3]Point = @splat(Point.zero);
        var reverse = sortIncreasingY(src, &pts);

        if (pts[2].y <= self.clip.top or pts[0].y >= self.clip.bottom) {
            return;
        }

        chopQuadInY(&self.clip, &pts);

        if (pts[0].x > pts[2].x) {
            std.mem.swap(Point, &pts[0], &pts[2]);
            reverse = !reverse;
        }
        std.debug.assert(pts[0].x <= pts[1].x);
        std.debug.assert(pts[1].x <= pts[2].x);

        if (pts[2].x <= self.clip.left) {
            self.pushVline(self.clip.left, pts[0].y, pts[2].y, reverse);
            return;
        }

        if (pts[0].x >= self.clip.right) {
            if (!self.can_cull_to_the_right) {
                self.pushVline(self.clip.right, pts[0].y, pts[2].y, reverse);
            }

            return;
        }

        var t: f32 = scalar.NORMALIZED_EXCLUSIVE_ANY;
        var tmp: [5]Point = @splat(Point.zero);

        if (pts[0].x < self.clip.left) {
            if (chopMonoQuadAtX(&pts, self.clip.left, &t)) {
                pg.chopQuadAt(&pts, t, &tmp);
                self.pushVline(self.clip.left, tmp[0].y, tmp[2].y, reverse);
                tmp[2].x = self.clip.left;
                tmp[3].x = @max(tmp[3].x, self.clip.left);

                pts[0] = tmp[2];
                pts[1] = tmp[3];
            } else {
                self.pushVline(self.clip.left, pts[0].y, pts[2].y, reverse);
                return;
            }
        }

        if (pts[2].x > self.clip.right) {
            if (chopMonoQuadAtX(&pts, self.clip.right, &t)) {
                pg.chopQuadAt(&pts, t, &tmp);
                tmp[1].x = @min(tmp[1].x, self.clip.right);
                tmp[2].x = self.clip.right;

                const q: [3]Point = tmp[0..3].*;
                self.pushQuad(&q, reverse);
                self.pushVline(self.clip.right, tmp[2].y, tmp[4].y, reverse);
            } else {
                pts[1].x = @min(pts[1].x, self.clip.right);
                pts[2].x = @min(pts[2].x, self.clip.right);
                self.pushQuad(&pts, reverse);
            }
        } else {
            self.pushQuad(&pts, reverse);
        }
    }

    fn pushQuad(self: *EdgeClipper, pts: *const [3]Point, reverse: bool) void {
        if (reverse) {
            self.edges.push(PathEdge{ .quad_to = .{ pts[2], pts[1], pts[0] } });
        } else {
            self.edges.push(PathEdge{ .quad_to = .{ pts[0], pts[1], pts[2] } });
        }
    }

    pub fn clipCubic(self: *EdgeClipper, p0: Point, p1: Point, p2: Point, p3: Point) ?ClippedEdges {
        const pts = [4]Point{ p0, p1, p2, p3 };
        const bounds = Rect.fromPoints(&pts) orelse return null;

        if (bounds.bottom > self.clip.top and bounds.top < self.clip.bottom) {
            if (tooBigForReliableFloatMath(&bounds)) {
                return self.clipLine(p0, p3);
            } else {
                var mono_y: [10]Point = @splat(Point.zero);
                const count_y = path_geometry.chopCubicAtYExtrema(&pts, &mono_y);
                for (0..count_y + 1) |y| {
                    var mono_x: [10]Point = @splat(Point.zero);
                    const y_points: [4]Point = mono_y[y * 3 ..][0..4].*;
                    const count_x = path_geometry.chopCubicAtXExtrema(&y_points, &mono_x);
                    for (0..count_x + 1) |x| {
                        const x_points: [4]Point = mono_x[x * 3 ..][0..4].*;
                        self.clipMonoCubic(&x_points);
                    }
                }
            }
        }

        if (self.edges.isEmpty()) {
            return null;
        } else {
            return self.edges;
        }
    }

    fn clipMonoCubic(self: *EdgeClipper, src: *const [4]Point) void {
        var pts: [4]Point = @splat(Point.zero);
        var reverse = sortIncreasingY(src, &pts);

        if (pts[3].y <= self.clip.top or pts[0].y >= self.clip.bottom) {
            return;
        }

        chopCubicInY(&self.clip, &pts);

        if (pts[0].x > pts[3].x) {
            std.mem.swap(Point, &pts[0], &pts[3]);
            std.mem.swap(Point, &pts[1], &pts[2]);
            reverse = !reverse;
        }

        if (pts[3].x <= self.clip.left) {
            self.pushVline(self.clip.left, pts[0].y, pts[3].y, reverse);
            return;
        }

        if (pts[0].x >= self.clip.right) {
            if (!self.can_cull_to_the_right) {
                self.pushVline(self.clip.right, pts[0].y, pts[3].y, reverse);
            }

            return;
        }

        if (pts[0].x < self.clip.left) {
            var tmp: [7]Point = @splat(Point.zero);
            chopMonoCubicAtX(&pts, self.clip.left, &tmp);
            self.pushVline(self.clip.left, tmp[0].y, tmp[3].y, reverse);

            tmp[3].x = self.clip.left;
            tmp[4].x = @max(tmp[4].x, self.clip.left);

            pts[0] = tmp[3];
            pts[1] = tmp[4];
            pts[2] = tmp[5];
        }

        if (pts[3].x > self.clip.right) {
            var tmp: [7]Point = @splat(Point.zero);
            chopMonoCubicAtX(&pts, self.clip.right, &tmp);
            tmp[3].x = self.clip.right;
            tmp[2].x = @min(tmp[2].x, self.clip.right);

            const c: [4]Point = tmp[0..4].*;
            self.pushCubic(&c, reverse);
            self.pushVline(self.clip.right, tmp[3].y, tmp[6].y, reverse);
        } else {
            self.pushCubic(&pts, reverse);
        }
    }

    fn pushCubic(self: *EdgeClipper, pts: *const [4]Point, reverse: bool) void {
        if (reverse) {
            self.edges.push(PathEdge{ .cubic_to = .{ pts[3], pts[2], pts[1], pts[0] } });
        } else {
            self.edges.push(PathEdge{ .cubic_to = .{ pts[0], pts[1], pts[2], pts[3] } });
        }
    }
};

pub const EdgeClipperIter = struct {
    edge_iter: PathEdgeIter,
    clip: Rect,
    can_cull_to_the_right: bool,

    pub fn init(p: *const Path, clip: Rect, can_cull_to_the_right: bool) EdgeClipperIter {
        return EdgeClipperIter{
            .edge_iter = edgeIter(p),
            .clip = clip,
            .can_cull_to_the_right = can_cull_to_the_right,
        };
    }

    pub fn next(self: *EdgeClipperIter) ?ClippedEdges {
        while (self.edge_iter.next()) |edge| {
            var clipper = EdgeClipper.init(self.clip, self.can_cull_to_the_right);

            switch (edge) {
                .line_to => |pts| {
                    if (clipper.clipLine(pts[0], pts[1])) |edges| {
                        return edges;
                    }
                },
                .quad_to => |pts| {
                    if (clipper.clipQuad(pts[0], pts[1], pts[2])) |edges| {
                        return edges;
                    }
                },
                .cubic_to => |pts| {
                    if (clipper.clipCubic(pts[0], pts[1], pts[2], pts[3])) |edges| {
                        return edges;
                    }
                },
            }
        }

        return null;
    }
};

fn quickReject(bounds: *const Rect, clip_rect: *const Rect) bool {
    return bounds.top >= clip_rect.bottom or bounds.bottom <= clip_rect.top;
}

// src[] must be monotonic in Y. This routine copies src into dst, and sorts
// it to be increasing in Y. If it had to reverse the order of the points,
// it returns true, otherwise it returns false
fn sortIncreasingY(src: []const Point, dst: []Point) bool {
    // We need the data to be monotonically increasing in Y.
    // Never fails, because src is always non-empty.
    if (src[0].y > src[src.len - 1].y) {
        for (0..src.len) |i| {
            dst[i] = src[src.len - 1 - i];
        }

        return true;
    } else {
        @memcpy(dst[0..src.len], src);
        return false;
    }
}

/// Modifies pts[] in place so that it is clipped in Y to the clip rect.
fn chopQuadInY(clip_rect: *const Rect, pts: *[3]Point) void {
    var t: f32 = scalar.NORMALIZED_EXCLUSIVE_ANY;
    var tmp: [5]Point = @splat(Point.zero);

    // are we partially above
    if (pts[0].y < clip_rect.top) {
        if (chopMonoQuadAtY(pts, clip_rect.top, &t)) {
            // take the 2nd chopped quad
            pg.chopQuadAt(pts, t, &tmp);
            // clamp to clean up imprecise numerics in the chop
            tmp[2].y = clip_rect.top;
            tmp[3].y = @max(tmp[3].y, clip_rect.top);

            pts[0] = tmp[2];
            pts[1] = tmp[3];
        } else {
            // if chop can't return a t, then the entire quad is above the clip
            for (pts) |*p| {
                if (p.y < clip_rect.top) {
                    p.y = clip_rect.top;
                }
            }
        }
    }

    // are we partially below
    if (pts[2].y > clip_rect.bottom) {
        if (chopMonoQuadAtY(pts, clip_rect.bottom, &t)) {
            pg.chopQuadAt(pts, t, &tmp);
            tmp[1].y = @min(tmp[1].y, clip_rect.bottom);
            tmp[2].y = clip_rect.bottom;

            pts[1] = tmp[1];
            pts[2] = tmp[2];
        } else {
            // if chop can't return a t, then the entire quad is below the clip
            for (pts) |*p| {
                if (p.y > clip_rect.bottom) {
                    p.y = clip_rect.bottom;
                }
            }
        }
    }
}

fn chopMonoQuadAtX(pts: *const [3]Point, x: f32, t: *f32) bool {
    return chopMonoQuadAt(pts[0].x, pts[1].x, pts[2].x, x, t);
}

fn chopMonoQuadAtY(pts: *const [3]Point, y: f32, t: *f32) bool {
    return chopMonoQuadAt(pts[0].y, pts[1].y, pts[2].y, y, t);
}

fn chopMonoQuadAt(c0: f32, c1: f32, c2: f32, target: f32, t: *f32) bool {
    const a = c0 - c1 - c1 + c2;
    const b = 2.0 * (c1 - c0);
    const c = c0 - target;

    var roots = pg.newTValues();
    const count = pg.findUnitQuadRoots(a, b, c, &roots);
    if (count != 0) {
        t.* = roots[0];
        return true;
    } else {
        return false;
    }
}

fn tooBigForReliableFloatMath(r: *const Rect) bool {
    const limit: f32 = @floatFromInt(@as(i32, 1) << 22);
    return r.left < -limit or r.top < -limit or r.right > limit or r.bottom > limit;
}

fn chopCubicInY(clip_rect: *const Rect, pts: *[4]Point) void {
    if (pts[0].y < clip_rect.top) {
        var tmp: [7]Point = @splat(Point.zero);
        chopMonoCubicAtY(pts, clip_rect.top, &tmp);

        if (tmp[3].y < clip_rect.top and tmp[4].y < clip_rect.top and tmp[5].y < clip_rect.top) {
            const tmp2: [4]Point = tmp[3..7].*;
            chopMonoCubicAtY(&tmp2, clip_rect.top, &tmp);
        }

        tmp[3].y = clip_rect.top;
        tmp[4].y = @max(tmp[4].y, clip_rect.top);

        pts[0] = tmp[3];
        pts[1] = tmp[4];
        pts[2] = tmp[5];
    }

    if (pts[3].y > clip_rect.bottom) {
        var tmp: [7]Point = @splat(Point.zero);
        chopMonoCubicAtY(pts, clip_rect.bottom, &tmp);
        tmp[3].y = clip_rect.bottom;
        tmp[2].y = @min(tmp[2].y, clip_rect.bottom);

        pts[1] = tmp[1];
        pts[2] = tmp[2];
        pts[3] = tmp[3];
    }
}

fn chopMonoCubicAtX(src: *const [4]Point, x: f32, dst: *[7]Point) void {
    if (path_geometry.chopMonoCubicAtX(src, x, dst)) {
        return;
    }

    const src_values = [4]f32{ src[0].x, src[1].x, src[2].x, src[3].x };
    pg.chopCubicAt2(src, monoCubicClosestT(&src_values, x), dst);
}

fn chopMonoCubicAtY(src: *const [4]Point, y: f32, dst: *[7]Point) void {
    if (path_geometry.chopMonoCubicAtY(src, y, dst)) {
        return;
    }

    const src_values = [4]f32{ src[0].y, src[1].y, src[2].y, src[3].y };
    pg.chopCubicAt2(src, monoCubicClosestT(&src_values, y), dst);
}

fn monoCubicClosestT(src: *const [4]f32, x_in: f32) f32 {
    var t: f32 = 0.5;
    var last_t: f32 = undefined;
    var best_t = t;
    var step: f32 = 0.25;
    const d = src[0];
    const a = src[3] + 3.0 * (src[1] - src[2]) - d;
    const b = 3.0 * (src[2] - src[1] - src[1] + d);
    const c = 3.0 * (src[1] - d);
    const x = x_in - d;
    var closest: f32 = tiny_path.SCALAR_MAX;
    while (true) {
        const loc = ((a * t + b) * t + c) * t;
        const dist = @abs(loc - x);
        if (closest > dist) {
            closest = dist;
            best_t = t;
        }

        last_t = t;
        t += if (loc < x) step else -step;
        step *= 0.5;

        if (!(closest > 0.25 and last_t != t)) {
            break;
        }
    }

    return scalar.normalizedExclusive(best_t).?;
}
