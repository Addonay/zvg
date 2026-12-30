//! Port of usvg/src/parser/marker.rs: `marker-start`, `marker-mid` and
//! `marker-end` are drawn as groups placed on the vertices of a path.
const std = @import("std");
const Allocator = std.mem.Allocator;
const svgtypes = @import("../svgtypes/root.zig");
const pathlib = @import("../path/root.zig");
const scalar = @import("../path/scalar.zig");
const tree = @import("../tree.zig");
const svgtree = @import("svgtree/root.zig");
const converter = @import("converter.zig");

const AId = svgtree.AId;
const EId = svgtree.EId;
const SvgNode = svgtree.SvgNode;
const Point = pathlib.Point;
const Transform = pathlib.Transform;
const Length = svgtypes.Length;

/// Similar to `tiny_skia_path::PathSegment`, but without the `QuadTo`.
const Segment = union(enum) {
    move_to: Point,
    line_to: Point,
    cubic_to: [3]Point,
    close,
};

/// The two points of an incoming or outgoing direction.
const Tangent = struct { Point, Point };

fn samePoint(a: Point, b: Point) bool {
    return scalar.approxEqUlps(a.x, b.x, 4) and scalar.approxEqUlps(a.y, b.y, 4);
}

/// Whether a path element has a marker, and is not in a `clipPath`.
pub fn isValid(node: SvgNode) bool {
    // `marker-*` attributes cannot be set on shapes inside a `clipPath`.
    var it = node.ancestors();
    while (it.next()) |n| {
        if (n.tagName() == .clip_path) return false;
    }

    const start = node.findAttribute(SvgNode, .marker_start);
    const mid = node.findAttribute(SvgNode, .marker_mid);
    const end = node.findAttribute(SvgNode, .marker_end);
    return start != null or mid != null or end != null;
}

/// Draws the markers of `node`, whose path is `path`, into `parent`.
pub fn convert(
    node: SvgNode,
    path: *const pathlib.Path,
    state: *const converter.State,
    cache: *converter.Cache,
    parent: *tree.Group,
) Allocator.Error!void {
    const list = [_]struct { AId, MarkerKind }{
        .{ .marker_start, .start },
        .{ .marker_mid, .middle },
        .{ .marker_end, .end },
    };

    for (list) |item| {
        var marker: ?SvgNode = null;
        if (node.findAttribute(SvgNode, item[0])) |link| {
            if (link.tagName() == .marker) {
                marker = link;
            }
        }

        if (marker) |m| {
            try resolve(node, path, m, item[1], state, cache, parent);
        }
    }
}

const MarkerKind = enum { start, middle, end };

const MarkerOrientation = union(enum) {
    auto,
    auto_start_reverse,
    angle: f32,
};

fn resolve(
    shape_node: SvgNode,
    path: *const pathlib.Path,
    marker_node: SvgNode,
    marker_kind: MarkerKind,
    state: *const converter.State,
    cache: *converter.Cache,
    parent: *tree.Group,
) Allocator.Error!void {
    const arena = cache.arena;
    const stroke_scale = strokeScale(shape_node, marker_node, state) orelse return;

    const r = convertRect(marker_node, state) orelse return;

    const view_box_ts: Transform = if (converter.parseViewbox(marker_node)) |vb| blk: {
        const view_box = tree.ViewBox{
            .rect = vb,
            .aspect = marker_node.attribute(svgtypes.AspectRatio, .preserve_aspect_ratio) orelse .{ .@"align" = .x_mid_y_mid, .slice = false },
        };
        break :blk view_box.toTransform(r.size());
    } else .identity;

    const has_overflow = blk: {
        const overflow = marker_node.attribute([]const u8, .overflow);
        // `overflow` is `hidden` by default.
        break :blk overflow == null or std.mem.eql(u8, overflow.?, "hidden") or std.mem.eql(u8, overflow.?, "scroll");
    };

    const clip_path: ?*tree.ClipPath = if (has_overflow) blk: {
        const inverted = view_box_ts.invert() orelse return;
        const clip_rect = r.size().toNonZeroRect(0.0, 0.0).?.transform(inverted) orelse return;

        const clip = try arena.create(tree.ClipPath);
        clip.* = .{ .id = try cache.genClipPathId() };
        const clip_shape = try arena.create(tree.Path);
        clip_shape.* = .{
            .data = try storePath(arena, try pathlib.PathBuilder.fromRect(arena, clip_rect.toRect())),
            .fill = .{},
        };
        try clip.root.children.append(arena, .{ .path = clip_shape });

        break :blk clip;
    } else null;

    // TODO: avoid allocation
    var segments: std.ArrayList(Segment) = .empty;
    var prev: Point = .{ .x = 0, .y = 0 };
    var prev_move: Point = .{ .x = 0, .y = 0 };
    var it = path.segments();
    while (it.next()) |seg| {
        switch (seg) {
            .move_to => |p| {
                try segments.append(arena, .{ .move_to = p });
                prev = p;
                prev_move = p;
            },
            .line_to => |p| {
                try segments.append(arena, .{ .line_to = p });
                prev = p;
            },
            .quad_to => |q| {
                const curve = quadToCurve(prev, q[0], q[1]);
                try segments.append(arena, .{ .cubic_to = curve });
                prev = curve[2];
            },
            .cubic_to => |c| {
                try segments.append(arena, .{ .cubic_to = c });
                prev = c[2];
            },
            .close => {
                try segments.append(arena, .close);
                prev = prev_move;
            },
        }
    }

    const orientation = convertOrientation(marker_node);
    const vertex_angles: []const f32 = switch (orientation) {
        .auto, .auto_start_reverse => try calcVertexAngles(arena, segments.items),
        .angle => &.{},
    };

    var drawer: Drawer = .{
        .orientation = orientation,
        .vertex_angles = vertex_angles,
        .view_box_ts = view_box_ts,
        .stroke_scale = stroke_scale,
        .r = r,
        .clip_path = clip_path,
        .parent = parent,
        .marker_node = marker_node,
        .state = state,
        .cache = cache,
    };
    try drawMarkers(segments.items, marker_kind, &drawer);
}

/// Places one marker on a vertex.
const Drawer = struct {
    orientation: MarkerOrientation,
    vertex_angles: []const f32,
    view_box_ts: Transform,
    stroke_scale: f32,
    r: pathlib.NonZeroRect,
    clip_path: ?*tree.ClipPath,
    parent: *tree.Group,
    marker_node: SvgNode,
    state: *const converter.State,
    cache: *converter.Cache,

    fn draw(self: *Drawer, p: Point, idx: usize) Allocator.Error!void {
        var ts = Transform.fromTranslate(p.x, p.y);

        const angle: f32 = switch (self.orientation) {
            .auto_start_reverse => if (idx == 0)
                @rem(self.vertex_angles[idx] + 180.0, 360.0)
            else
                self.vertex_angles[idx],
            .auto => self.vertex_angles[idx],
            .angle => |a| a,
        };

        if (!scalar.approxZeroUlps(angle, 4)) {
            ts = ts.preRotate(angle);
        }

        const scale = self.view_box_ts.getScale();
        ts = ts.preScale(scale[0] * self.stroke_scale, scale[1] * self.stroke_scale);
        ts = ts.preTranslate(-self.r.x(), -self.r.y());

        // TODO: do not create a group when no clipPath
        var g: tree.Group = .{
            .transform = ts,
            .abs_transform = self.parent.abs_transform.preConcat(ts),
            .clip_path = self.clip_path,
        };

        var marker_state = self.state.*;
        marker_state.inside_marker = true;
        try converter.convertChildren(self.marker_node, &marker_state, self.cache, &g);

        if (g.hasChildren()) {
            try converter.appendGroup(self.cache.arena, self.parent, g);
        }
    }
};

fn strokeScale(path_node: SvgNode, marker_node: SvgNode, state: *const converter.State) ?f32 {
    if (marker_node.attribute([]const u8, .marker_units)) |units| {
        if (std.mem.eql(u8, units, "userSpaceOnUse")) return 1.0;
    }
    return converter.resolveValidLength(path_node, .stroke_width, state, 1.0);
}

fn drawMarkers(path: []const Segment, kind: MarkerKind, drawer: *Drawer) Allocator.Error!void {
    if (path.len == 0) return;
    switch (kind) {
        .start => {
            if (std.meta.activeTag(path[0]) == .move_to) try drawer.draw(path[0].move_to, 0);
        },
        .middle => {
            const total = path.len - 1;
            var i: usize = 1;
            while (i < total) {
                const p: Point = switch (path[i]) {
                    .move_to => |pt| pt,
                    .line_to => |pt| pt,
                    .cubic_to => |c| c[2],
                    .close => {
                        i += 1;
                        continue;
                    },
                };

                try drawer.draw(p, i);

                i += 1;
            }
        },
        .end => {
            const idx = path.len - 1;
            switch (path[idx]) {
                .line_to => |p| try drawer.draw(p, idx),
                .cubic_to => |c| try drawer.draw(c[2], idx),
                .close => {
                    const p = getSubpathStart(path, idx);
                    try drawer.draw(p, idx);
                },
                .move_to => {},
            }
        },
    }
}

fn calcVertexAngles(arena: Allocator, path: []const Segment) Allocator.Error![]f32 {
    const n = path.len;
    const preceding_end = try arena.alloc(?Tangent, n);
    @memset(preceding_end, null);
    var last: ?Tangent = null;
    for (0..n) |idx| {
        if (std.meta.activeTag(path[idx]) == .move_to) {
            last = null;
            continue;
        }
        preceding_end[idx] = last;
        last = endTangent(path, idx) orelse last;
    }

    const following_start = try arena.alloc(?Tangent, n);
    @memset(following_start, null);
    var next: ?Tangent = null;
    var ridx = n;
    while (ridx > 0) {
        ridx -= 1;
        if (std.meta.activeTag(path[ridx]) == .move_to) {
            next = null;
            continue;
        }
        following_start[ridx] = next;
        next = startTangent(path, ridx) orelse next;
    }

    const angles = try arena.alloc(f32, n);
    @memset(angles, 0.0);
    var start: usize = 0;
    while (start < n) {
        var end: usize = n;
        var k = start + 1;
        while (k < n) : (k += 1) {
            if (std.meta.activeTag(path[k]) == .move_to) {
                end = k;
                break;
            }
        }
        const closed = std.meta.activeTag(path[end - 1]) == .close;

        for (start..end) |idx| {
            var preceding: ?usize = null;
            var following: ?usize = null;
            if (closed and (std.meta.activeTag(path[idx]) == .move_to or std.meta.activeTag(path[idx]) == .close)) {
                preceding = end - 1;
                following = start + 1;
            } else {
                preceding = if (idx > start) idx else null;
                following = if (idx + 1 < end) idx + 1 else null;
            }

            const incoming: ?Tangent = if (preceding) |pi| endDirection(path, preceding_end, following_start, pi) else null;
            const outgoing: ?Tangent = if (following) |fi| startDirection(path, preceding_end, following_start, fi) else null;
            angles[idx] = if (incoming) |inc| blk: {
                if (outgoing) |out| break :blk calcAngle(inc, out);
                break :blk calcAngle(inc, inc);
            } else if (outgoing) |out| calcAngle(out, out) else 0.0;
        }

        start = end;
    }

    return angles;
}

fn startDirection(path: []const Segment, preceding_end: []const ?Tangent, following_start: []const ?Tangent, idx: usize) ?Tangent {
    return startTangent(path, idx) orelse preceding_end[idx] orelse following_start[idx];
}

fn endDirection(path: []const Segment, preceding_end: []const ?Tangent, following_start: []const ?Tangent, idx: usize) ?Tangent {
    return endTangent(path, idx) orelse following_start[idx] orelse preceding_end[idx];
}

fn startTangent(path: []const Segment, idx: usize) ?Tangent {
    const towards: [3]Point = switch (path[idx]) {
        .move_to => return null,
        .line_to => |p| .{ p, p, p },
        .cubic_to => |c| c,
        .close => blk: {
            const s = getSubpathStart(path, idx);
            break :blk .{ s, s, s };
        },
    };
    const from = getPrevVertex(path, idx);
    for (towards) |p| {
        if (!samePoint(from, p)) return .{ from, p };
    }
    return null;
}

fn endTangent(path: []const Segment, idx: usize) ?Tangent {
    const prev = getPrevVertex(path, idx);
    var to: Point = undefined;
    var from: [3]Point = undefined;
    switch (path[idx]) {
        .move_to => return null,
        .line_to => |p| {
            to = p;
            from = .{ prev, prev, prev };
        },
        .cubic_to => |c| {
            to = c[2];
            from = .{ c[1], c[0], prev };
        },
        .close => {
            to = getSubpathStart(path, idx);
            from = .{ prev, prev, prev };
        },
    }
    for (from) |p| {
        if (!samePoint(p, to)) return .{ p, to };
    }
    return null;
}

fn calcAngle(inc: Tangent, out: Tangent) f32 {
    const pi: f32 = std.math.pi;
    const frac_pi_2: f32 = std.math.pi / 2.0;

    const in_a = vectorAngle(inc[1].x - inc[0].x, inc[1].y - inc[0].y);
    const out_a = vectorAngle(out[1].x - out[0].x, out[1].y - out[0].y);
    const d = (out_a - in_a) * 0.5;

    var angle = in_a + d;
    if (frac_pi_2 < @abs(d)) {
        angle -= pi;
    }

    return normalize(angle) * 57.2957795130823208767981548141051703;
}

fn normalize(rad: f32) f32 {
    const pi: f32 = std.math.pi;
    const v = @rem(rad, pi * 2.0);
    return if (v < 0.0) v + pi * 2.0 else v;
}

fn vectorAngle(vx: f32, vy: f32) f32 {
    const rad = std.math.atan2(vy, vx);
    return if (std.math.isNan(rad)) 0.0 else normalize(rad);
}

fn getSubpathStart(segments: []const Segment, idx: usize) Point {
    // The segments before `idx`, last first.
    var i = idx;
    while (i > 0) {
        i -= 1;
        if (std.meta.activeTag(segments[i]) == .move_to) return segments[i].move_to;
    }
    return .{ .x = 0, .y = 0 };
}

fn getPrevVertex(segments: []const Segment, idx: usize) Point {
    return switch (segments[idx - 1]) {
        .move_to => |p| p,
        .line_to => |p| p,
        .cubic_to => |c| c[2],
        .close => getSubpathStart(segments, idx),
    };
}

fn convertRect(node: SvgNode, state: *const converter.State) ?pathlib.NonZeroRect {
    return pathlib.NonZeroRect.fromXywh(
        converter.convertUserLength(node, .ref_x, state, Length.init(0, .none)),
        converter.convertUserLength(node, .ref_y, state, Length.init(0, .none)),
        converter.convertUserLength(node, .marker_width, state, Length.init(3, .none)),
        converter.convertUserLength(node, .marker_height, state, Length.init(3, .none)),
    );
}

fn convertOrientation(node: SvgNode) MarkerOrientation {
    if (node.attribute([]const u8, .orient)) |value| {
        if (std.mem.eql(u8, value, "auto")) return .auto;
        if (std.mem.eql(u8, value, "auto-start-reverse")) return .auto_start_reverse;
    }
    if (node.attribute(svgtypes.Angle, .orient)) |angle| {
        return .{ .angle = @floatCast(angle.toDegrees()) };
    }
    return .{ .angle = 0.0 };
}

fn quadToCurve(prev: Point, p1: Point, p: Point) [3]Point {
    return .{
        .{ .x = calc(prev.x, p1.x), .y = calc(prev.y, p1.y) },
        .{ .x = calc(p.x, p1.x), .y = calc(p.y, p1.y) },
        p,
    };
}

fn calc(n1: f32, n2: f32) f32 {
    return (n1 + n2 * 2.0) / 3.0;
}

fn storePath(arena: Allocator, path: pathlib.Path) Allocator.Error!*const pathlib.Path {
    const ptr = try arena.create(pathlib.Path);
    ptr.* = path;
    return ptr;
}
