//! Port of usvg/src/parser/shapes.rs: the basic shapes and `path` data become
//! paths. The kurbo pieces it uses (cubic arc length, quadratic raise, SVG arc
//! to cubic curves) are ported from `.ref/kurbo` at the bottom of this file.
const std = @import("std");
const Allocator = std.mem.Allocator;
const svgtypes = @import("../svgtypes/root.zig");
const pathlib = @import("../path/root.zig");
const scalar = @import("../path/scalar.zig");
const tree = @import("../tree.zig");
const svgtree = @import("svgtree/root.zig");
const converter = @import("converter.zig");
const units = @import("units.zig");

const AId = svgtree.AId;
const EId = svgtree.EId;
const SvgNode = svgtree.SvgNode;
const Length = svgtypes.Length;
const Builder = pathlib.PathBuilder;
const Point = pathlib.Point;

const log = std.log.scoped(.zvg);

/// The path of a basic shape or path element, or null when it is skipped.
pub fn convert(node: SvgNode, state: *const converter.State, cache: *converter.Cache) Allocator.Error!?*const pathlib.Path {
    return switch (node.tagName() orelse return null) {
        .rect => convertRect(node, state, cache),
        .circle => convertCircle(node, state, cache),
        .ellipse => convertEllipse(node, state, cache),
        .line => convertLine(node, state, cache),
        .polyline => convertPolyline(node, cache),
        .polygon => convertPolygon(node, cache),
        .path => convertPath(node, cache),
        else => null,
    };
}

fn convertPath(node: SvgNode, cache: *converter.Cache) Allocator.Error!?*const pathlib.Path {
    const value = node.attribute([]const u8, .d) orelse return null;
    return convertPathData(cache, value);
}

/// Parses path data into a path. Syntax errors end the path where they are.
pub fn convertPathData(cache: *converter.Cache, value: []const u8) Allocator.Error!?*const pathlib.Path {
    const arena = cache.arena;
    var builder = Builder.init;
    var parser = svgtypes.SimplifyingPathParser.init(arena, value);
    while (true) {
        const segment = (parser.next() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                log.warn("Error during path parsing: {}", .{err});
                break;
            },
        }) orelse break;

        switch (segment) {
            .move_to => |s| try builder.moveTo(arena, @floatCast(s.x), @floatCast(s.y)),
            .line_to => |s| try builder.lineTo(arena, @floatCast(s.x), @floatCast(s.y)),
            .quadratic => |s| try builder.quadTo(arena, @floatCast(s.x1), @floatCast(s.y1), @floatCast(s.x), @floatCast(s.y)),
            .curve_to => |s| try builder.cubicTo(
                arena,
                @floatCast(s.x1),
                @floatCast(s.y1),
                @floatCast(s.x2),
                @floatCast(s.y2),
                @floatCast(s.x),
                @floatCast(s.y),
            ),
            .close_path => try builder.close(arena),
        }
    }

    return finish(cache, &builder);
}

/// The `pathLength` the author gave the element, if it is usable.
pub fn authorPathLength(node: SvgNode) ?f32 {
    const length = node.attribute(f32, .path_length) orelse return null;
    if (std.math.isFinite(length) and length >= 0.0) return length;
    return null;
}

/// The length of a path as the author measures it: each curve by its arc length.
pub fn pathLength(path: *const pathlib.Path) f64 {
    if (path.points.len == 0) return 0.0;
    var prev_mx: f32 = path.points[0].x;
    var prev_my: f32 = path.points[0].y;
    var prev_x: f32 = prev_mx;
    var prev_y: f32 = prev_my;

    var length: f64 = 0.0;
    var it = path.segments();
    while (it.next()) |seg| {
        if (std.meta.activeTag(seg) == .move_to) {
            const p = seg.move_to;
            prev_mx = p.x;
            prev_my = p.y;
            prev_x = p.x;
            prev_y = p.y;
            continue;
        }
        const curve: CubicBez = switch (seg) {
            .move_to => unreachable,
            .line_to => |p| createCurveFromLine(prev_x, prev_y, p.x, p.y),
            .quad_to => |q| (QuadBez{
                .p0 = .{ .x = @floatCast(prev_x), .y = @floatCast(prev_y) },
                .p1 = .{ .x = @floatCast(q[0].x), .y = @floatCast(q[0].y) },
                .p2 = .{ .x = @floatCast(q[1].x), .y = @floatCast(q[1].y) },
            }).raise(),
            .cubic_to => |c| CubicBez{
                .p0 = .{ .x = @floatCast(prev_x), .y = @floatCast(prev_y) },
                .p1 = .{ .x = @floatCast(c[0].x), .y = @floatCast(c[0].y) },
                .p2 = .{ .x = @floatCast(c[1].x), .y = @floatCast(c[1].y) },
                .p3 = .{ .x = @floatCast(c[2].x), .y = @floatCast(c[2].y) },
            },
            .close => createCurveFromLine(prev_x, prev_y, prev_mx, prev_my),
        };

        length += curve.arclen(0.5);
        prev_x = @floatCast(curve.p3.x);
        prev_y = @floatCast(curve.p3.y);
    }

    return length;
}

fn createCurveFromLine(px: f32, py: f32, x: f32, y: f32) CubicBez {
    const line = Line{
        .p0 = .{ .x = @floatCast(px), .y = @floatCast(py) },
        .p1 = .{ .x = @floatCast(x), .y = @floatCast(y) },
    };
    const p1 = line.eval(0.33);
    const p2 = line.eval(0.66);
    return .{ .p0 = line.p0, .p1 = p1, .p2 = p2, .p3 = line.p1 };
}

fn convertRect(node: SvgNode, state: *const converter.State, cache: *converter.Cache) Allocator.Error!?*const pathlib.Path {
    // 'width' and 'height' attributes must be positive and non-zero.
    const width = converter.convertUserLength(node, .width, state, Length.init(0, .none));
    const height = converter.convertUserLength(node, .height, state, Length.init(0, .none));
    if (!scalar.isValidLength(width)) {
        log.warn("Rect '{s}' has an invalid 'width' value. Skipped.", .{node.elementId()});
        return null;
    }
    if (!scalar.isValidLength(height)) {
        log.warn("Rect '{s}' has an invalid 'height' value. Skipped.", .{node.elementId()});
        return null;
    }

    const x = converter.convertUserLength(node, .x, state, Length.init(0, .none));
    const y = converter.convertUserLength(node, .y, state, Length.init(0, .none));

    const radii = resolveRxRy(node, state);
    var rx = radii[0];
    var ry = radii[1];

    // Clamp rx/ry to the half of the width/height.
    //
    // Should be done only after resolving.
    if (rx > width / 2.0) rx = width / 2.0;
    if (ry > height / 2.0) ry = height / 2.0;

    // Conversion according to https://www.w3.org/TR/SVG11/shapes.html#RectElement
    if (scalar.approxEqUlps(rx, 0.0, 4)) {
        const rect = pathlib.Rect.fromXywh(x, y, width, height) orelse return null;
        return storePath(cache, try Builder.fromRect(cache.arena, rect));
    }

    var builder = Builder.init;
    const arena = cache.arena;
    try builder.moveTo(arena, x + rx, y);

    try builder.lineTo(arena, x + width - rx, y);
    try arcTo(arena, &builder, rx, ry, 0.0, false, true, x + width, y + ry);

    try builder.lineTo(arena, x + width, y + height - ry);
    try arcTo(arena, &builder, rx, ry, 0.0, false, true, x + width - rx, y + height);

    try builder.lineTo(arena, x + rx, y + height);
    try arcTo(arena, &builder, rx, ry, 0.0, false, true, x, y + height - ry);

    try builder.lineTo(arena, x, y + ry);
    try arcTo(arena, &builder, rx, ry, 0.0, false, true, x + rx, y);

    try builder.close(arena);

    return finish(cache, &builder);
}

fn resolveRxRy(node: SvgNode, state: *const converter.State) struct { f32, f32 } {
    var rx_opt = node.attribute(Length, .rx);
    var ry_opt = node.attribute(Length, .ry);

    // Remove negative values first.
    if (rx_opt) |v| {
        if (v.number < 0.0) rx_opt = null;
    }
    if (ry_opt) |v| {
        if (v.number < 0.0) ry_opt = null;
    }

    // Resolve.
    if (rx_opt) |rx_len| {
        const rx = units.convertUserLength(rx_len, node, .rx, state);
        if (ry_opt) |ry_len| {
            return .{ rx, units.convertUserLength(ry_len, node, .ry, state) };
        }
        return .{ rx, rx };
    }
    if (ry_opt) |ry_len| {
        const ry = units.convertUserLength(ry_len, node, .ry, state);
        return .{ ry, ry };
    }
    return .{ 0.0, 0.0 };
}

fn convertLine(node: SvgNode, state: *const converter.State, cache: *converter.Cache) Allocator.Error!?*const pathlib.Path {
    const x1 = converter.convertUserLength(node, .x1, state, Length.init(0, .none));
    const y1 = converter.convertUserLength(node, .y1, state, Length.init(0, .none));
    const x2 = converter.convertUserLength(node, .x2, state, Length.init(0, .none));
    const y2 = converter.convertUserLength(node, .y2, state, Length.init(0, .none));

    var builder = Builder.init;
    try builder.moveTo(cache.arena, x1, y1);
    try builder.lineTo(cache.arena, x2, y2);
    return finish(cache, &builder);
}

fn convertPolyline(node: SvgNode, cache: *converter.Cache) Allocator.Error!?*const pathlib.Path {
    var builder = (try pointsToPath(node, cache, "Polyline")) orelse return null;
    return finish(cache, &builder);
}

fn convertPolygon(node: SvgNode, cache: *converter.Cache) Allocator.Error!?*const pathlib.Path {
    var builder = (try pointsToPath(node, cache, "Polygon")) orelse return null;
    try builder.close(cache.arena);
    return finish(cache, &builder);
}

fn pointsToPath(node: SvgNode, cache: *converter.Cache, eid: []const u8) Allocator.Error!?Builder {
    const arena = cache.arena;
    var builder = Builder.init;
    if (node.attribute([]const u8, .points)) |text| {
        var parser = svgtypes.PointsParser.init(text);
        while (parser.next()) |xy| {
            const x: f32 = @floatCast(xy[0]);
            const y: f32 = @floatCast(xy[1]);
            if (builder.isEmpty()) {
                try builder.moveTo(arena, x, y);
            } else {
                try builder.lineTo(arena, x, y);
            }
        }
    } else {
        log.warn("{s} '{s}' has an invalid 'points' value. Skipped.", .{ eid, node.elementId() });
        return null;
    }

    // 'polyline' and 'polygon' elements must contain at least 2 points.
    if (builder.len() < 2) {
        log.warn("{s} '{s}' has less than 2 points. Skipped.", .{ eid, node.elementId() });
        return null;
    }

    return builder;
}

fn convertCircle(node: SvgNode, state: *const converter.State, cache: *converter.Cache) Allocator.Error!?*const pathlib.Path {
    const cx = converter.convertUserLength(node, .cx, state, Length.init(0, .none));
    const cy = converter.convertUserLength(node, .cy, state, Length.init(0, .none));
    const r = converter.convertUserLength(node, .r, state, Length.init(0, .none));

    if (!scalar.isValidLength(r)) {
        log.warn("Circle '{s}' has an invalid 'r' value. Skipped.", .{node.elementId()});
        return null;
    }

    return ellipseToPath(cache, cx, cy, r, r);
}

fn convertEllipse(node: SvgNode, state: *const converter.State, cache: *converter.Cache) Allocator.Error!?*const pathlib.Path {
    const cx = converter.convertUserLength(node, .cx, state, Length.init(0, .none));
    const cy = converter.convertUserLength(node, .cy, state, Length.init(0, .none));
    const rx, const ry = resolveRxRy(node, state);

    if (!scalar.isValidLength(rx)) {
        log.warn("Ellipse '{s}' has an invalid 'rx' value. Skipped.", .{node.elementId()});
        return null;
    }

    if (!scalar.isValidLength(ry)) {
        log.warn("Ellipse '{s}' has an invalid 'ry' value. Skipped.", .{node.elementId()});
        return null;
    }

    return ellipseToPath(cache, cx, cy, rx, ry);
}

fn ellipseToPath(cache: *converter.Cache, cx: f32, cy: f32, rx: f32, ry: f32) Allocator.Error!?*const pathlib.Path {
    const arena = cache.arena;
    var builder = Builder.init;
    try builder.moveTo(arena, cx + rx, cy);
    try arcTo(arena, &builder, rx, ry, 0.0, false, true, cx, cy + ry);
    try arcTo(arena, &builder, rx, ry, 0.0, false, true, cx - rx, cy);
    try arcTo(arena, &builder, rx, ry, 0.0, false, true, cx, cy - ry);
    try arcTo(arena, &builder, rx, ry, 0.0, false, true, cx + rx, cy);
    try builder.close(arena);
    return finish(cache, &builder);
}

/// `PathBuilderExt::arc_to`: appends an SVG arc from the last point.
fn arcTo(
    arena: Allocator,
    builder: *Builder,
    rx: f32,
    ry: f32,
    x_axis_rotation: f32,
    large_arc: bool,
    sweep: bool,
    x: f32,
    y: f32,
) Allocator.Error!void {
    const prev = builder.lastPoint() orelse return;

    const svg_arc = SvgArc{
        .from = .{ .x = @floatCast(prev.x), .y = @floatCast(prev.y) },
        .to = .{ .x = @floatCast(x), .y = @floatCast(y) },
        .radii = .{ .x = @floatCast(rx), .y = @floatCast(ry) },
        .x_rotation = toRadians(@floatCast(x_axis_rotation)),
        .large_arc = large_arc,
        .sweep = sweep,
    };

    if (KArc.fromSvgArc(svg_arc)) |arc| {
        // The number of curves grows with the ratio of radius and tolerance.
        const tolerance = @max(vec2Hypot(arc.radii) * 1e-9, 0.1);
        try appendArc(arena, builder, arc, tolerance);
    } else {
        try builder.lineTo(arena, x, y);
    }
}

/// Finishes a builder into a path that lives in the arena.
fn finish(cache: *converter.Cache, builder: *Builder) Allocator.Error!?*const pathlib.Path {
    const path = (try builder.finish(cache.arena)) orelse return null;
    return storePath(cache, path);
}

fn storePath(cache: *converter.Cache, path: pathlib.Path) Allocator.Error!*const pathlib.Path {
    const ptr = try cache.arena.create(pathlib.Path);
    ptr.* = path;
    return ptr;
}

// Degrees and radians as Rust's `f32::to_degrees` and `f64::to_radians`.

fn toRadians(deg: f64) f64 {
    return deg * (std.math.pi / 180.0);
}

// The kurbo part.

const V = struct {
    x: f64,
    y: f64,

    fn add(a: V, b: V) V {
        return .{ .x = a.x + b.x, .y = a.y + b.y };
    }
    fn sub(a: V, b: V) V {
        return .{ .x = a.x - b.x, .y = a.y - b.y };
    }
    fn scale(s: f64, a: V) V {
        return .{ .x = a.x * s, .y = a.y * s };
    }
    fn dot(a: V, b: V) f64 {
        return a.x * b.x + a.y * b.y;
    }
    fn midpoint(a: V, b: V) V {
        return .{ .x = 0.5 * (a.x + b.x), .y = 0.5 * (a.y + b.y) };
    }
};

fn vec2Hypot(v: V) f64 {
    return @sqrt(V.dot(v, v));
}

const Line = struct {
    p0: V,
    p1: V,

    /// `Point::lerp`.
    fn eval(self: Line, t: f64) V {
        return V.add(self.p0, V.scale(t, V.sub(self.p1, self.p0)));
    }
};

const QuadBez = struct {
    p0: V,
    p1: V,
    p2: V,

    /// Raise the order by 1: the cubic that is exactly this quadratic.
    fn raise(self: QuadBez) CubicBez {
        const two_thirds = 2.0 / 3.0;
        return .{
            .p0 = self.p0,
            .p1 = V.add(self.p0, V.scale(two_thirds, V.sub(self.p1, self.p0))),
            .p2 = V.add(self.p2, V.scale(two_thirds, V.sub(self.p1, self.p2))),
            .p3 = self.p2,
        };
    }
};

const CubicBez = struct {
    p0: V,
    p1: V,
    p2: V,
    p3: V,

    fn eval(self: CubicBez, t: f64) V {
        const mt = 1.0 - t;
        const inner_a = V.add(V.scale(mt * 3.0, self.p2), V.scale(t, self.p3));
        const inner_b = V.add(V.scale(mt * mt * 3.0, self.p1), V.scale(t, inner_a));
        return V.add(V.scale(mt * mt * mt, self.p0), V.scale(t, inner_b));
    }

    /// Subdivide into halves, using de Casteljau.
    fn subdivide(self: CubicBez) [2]CubicBez {
        const pm = self.eval(0.5);
        return .{
            .{
                .p0 = self.p0,
                .p1 = V.midpoint(self.p0, self.p1),
                .p2 = V.scale(0.25, V.add(V.add(self.p0, V.scale(2.0, self.p1)), self.p2)),
                .p3 = pm,
            },
            .{
                .p0 = pm,
                .p1 = V.scale(0.25, V.add(V.add(self.p1, V.scale(2.0, self.p2)), self.p3)),
                .p2 = V.midpoint(self.p2, self.p3),
                .p3 = self.p3,
            },
        };
    }

    /// Arc length, by adaptive subdivision with Gauss-Legendre quadrature.
    fn arclen(self: CubicBez, accuracy: f64) f64 {
        return arclenRec(self, accuracy, 0);
    }
};

fn arclenQuadratureCore(coeffs: []const [2]f64, dm: V, dm1: V, dm2: V) f64 {
    var sum: f64 = 0.0;
    for (coeffs) |c| {
        const wi = c[0];
        const xi = c[1];
        const d = V.add(dm, V.scale(xi * xi, dm2));
        const dpx = vec2Hypot(V.add(d, V.scale(xi, dm1)));
        const dmx = vec2Hypot(V.sub(d, V.scale(xi, dm1)));
        sum += (@sqrt(2.25) * wi) * (dpx + dmx);
    }
    return sum;
}

fn arclenRec(c: CubicBez, accuracy: f64, depth: usize) f64 {
    const d03 = V.sub(c.p3, c.p0);
    const d01 = V.sub(c.p1, c.p0);
    const d12 = V.sub(c.p2, c.p1);
    const d23 = V.sub(c.p3, c.p2);
    const lp_lc = vec2Hypot(d01) + vec2Hypot(d12) + vec2Hypot(d23) - vec2Hypot(d03);
    const dd1 = V.sub(d12, d01);
    const dd2 = V.sub(d23, d12);
    // The following values don't have the factor of 3 for first deriv.
    const dm = V.add(V.scale(0.25, V.add(d01, d23)), V.scale(0.5, d12)); // first derivative at midpoint
    const dm1 = V.scale(0.5, V.add(dd2, dd1)); // second derivative at midpoint
    const dm2 = V.scale(0.25, V.sub(dd2, dd1)); // 0.5 * (third derivative at midpoint)

    var est: f64 = 0.0;
    for (gauss_legendre_coeffs_8) |c8| {
        const wi = c8[0];
        const xi = c8[1];
        const d_norm2 = V.dot(V.add(V.add(dm, V.scale(xi, dm1)), V.scale(xi * xi, dm2)), V.add(V.add(dm, V.scale(xi, dm1)), V.scale(xi * xi, dm2)));
        const dd_inner = V.add(dm1, V.scale(2.0 * xi, dm2));
        const dd_norm2 = V.dot(dd_inner, dd_inner);
        est += wi * (dd_norm2 / d_norm2);
    }
    const est_gauss8_error = @min(powi(est, 3) * 2.5e-6, 3e-2) * lp_lc;
    if (est_gauss8_error < accuracy) {
        return arclenQuadratureCore(&gauss_legendre_coeffs_8_half, dm, dm1, dm2);
    }
    const est_gauss16_error = @min(powi(est, 6) * 1.5e-11, 9e-3) * lp_lc;
    if (est_gauss16_error < accuracy) {
        return arclenQuadratureCore(&gauss_legendre_coeffs_16_half, dm, dm1, dm2);
    }
    const est_gauss24_error = @min(powi(est, 9) * 3.5e-16, 3.5e-3) * lp_lc;
    if (est_gauss24_error < accuracy or depth >= 20) {
        return arclenQuadratureCore(&gauss_legendre_coeffs_24_half, dm, dm1, dm2);
    }
    const halves = c.subdivide();
    return arclenRec(halves[0], accuracy * 0.5, depth + 1) + arclenRec(halves[1], accuracy * 0.5, depth + 1);
}

/// `f64::powi` as the compiler runtime computes it (repeated squaring), so
/// the rounding matches Rust.
fn powi(base: f64, exp: i32) f64 {
    var a = base;
    var b = exp;
    var r: f64 = 1.0;
    while (true) {
        if (b & 1 != 0) r *= a;
        b = @divTrunc(b, 2);
        if (b == 0) break;
        a *= a;
    }
    return r;
}

const gauss_legendre_coeffs_8 = [_][2]f64{
    .{ 0.3626837833783620, -0.1834346424956498 },
    .{ 0.3626837833783620, 0.1834346424956498 },
    .{ 0.3137066458778873, -0.5255324099163290 },
    .{ 0.3137066458778873, 0.5255324099163290 },
    .{ 0.2223810344533745, -0.7966664774136267 },
    .{ 0.2223810344533745, 0.7966664774136267 },
    .{ 0.1012285362903763, -0.9602898564975363 },
    .{ 0.1012285362903763, 0.9602898564975363 },
};

const gauss_legendre_coeffs_8_half = [_][2]f64{
    .{ 0.3626837833783620, 0.1834346424956498 },
    .{ 0.3137066458778873, 0.5255324099163290 },
    .{ 0.2223810344533745, 0.7966664774136267 },
    .{ 0.1012285362903763, 0.9602898564975363 },
};

const gauss_legendre_coeffs_16_half = [_][2]f64{
    .{ 0.1894506104550685, 0.0950125098376374 },
    .{ 0.1826034150449236, 0.2816035507792589 },
    .{ 0.1691565193950025, 0.4580167776572274 },
    .{ 0.1495959888165767, 0.6178762444026438 },
    .{ 0.1246289712555339, 0.7554044083550030 },
    .{ 0.0951585116824928, 0.8656312023878318 },
    .{ 0.0622535239386479, 0.9445750230732326 },
    .{ 0.0271524594117541, 0.9894009349916499 },
};

const gauss_legendre_coeffs_24_half = [_][2]f64{
    .{ 0.1279381953467522, 0.0640568928626056 },
    .{ 0.1258374563468283, 0.1911188674736163 },
    .{ 0.1216704729278034, 0.3150426796961634 },
    .{ 0.1155056680537256, 0.4337935076260451 },
    .{ 0.1074442701159656, 0.5454214713888396 },
    .{ 0.0976186521041139, 0.6480936519369755 },
    .{ 0.0861901615319533, 0.7401241915785544 },
    .{ 0.0733464814110803, 0.8200019859739029 },
    .{ 0.0592985849154368, 0.8864155270044011 },
    .{ 0.0442774388174198, 0.9382745520027328 },
    .{ 0.0285313886289337, 0.9747285559713095 },
    .{ 0.0123412297999872, 0.9951872199970213 },
};

/// `kurbo::SvgArc`: an arc as the SVG path syntax gives it.
const SvgArc = struct {
    from: V,
    to: V,
    radii: V,
    /// Radians.
    x_rotation: f64,
    large_arc: bool,
    sweep: bool,

    fn isStraightLine(self: SvgArc) bool {
        return @abs(self.radii.x) <= 1e-5 or @abs(self.radii.y) <= 1e-5 or
            (self.from.x == self.to.x and self.from.y == self.to.y);
    }
};

/// `kurbo::Arc`: centre, radii, angles.
const KArc = struct {
    center: V,
    radii: V,
    start_angle: f64,
    sweep_angle: f64,
    x_rotation: f64,

    /// `kurbo::Arc::from_svg_arc`: null when the arc is a straight line.
    fn fromSvgArc(arc: SvgArc) ?KArc {
        // Have to check this first, otherwise `sum_of_sq` will be 0.
        if (arc.isStraightLine()) return null;

        var rx = @abs(arc.radii.x);
        var ry = @abs(arc.radii.y);

        const xr = @rem(arc.x_rotation, 2.0 * std.math.pi);
        const sin_phi = @sin(xr);
        const cos_phi = @cos(xr);
        const hd_x = (arc.from.x - arc.to.x) * 0.5;
        const hd_y = (arc.from.y - arc.to.y) * 0.5;
        const hs_x = (arc.from.x + arc.to.x) * 0.5;
        const hs_y = (arc.from.y + arc.to.y) * 0.5;

        // F6.5.1
        const p = V{
            .x = cos_phi * hd_x + sin_phi * hd_y,
            .y = -sin_phi * hd_x + cos_phi * hd_y,
        };

        // Sanitize the radii.
        // If rf > 1 it means the radii are too small for the arc to
        // possibly connect the end points. In this situation we scale
        // them up according to the formula provided by the SVG spec.

        // F6.6.2
        const rf = p.x * p.x / (rx * rx) + p.y * p.y / (ry * ry);
        if (rf > 1.0) {
            const scale = @sqrt(rf);
            rx *= scale;
            ry *= scale;
        }

        const rxry = rx * ry;
        const rxpy = rx * p.y;
        const rypx = ry * p.x;
        const sum_of_sq = rxpy * rxpy + rypx * rypx;

        // F6.5.2
        const sign_coe: f64 = if (arc.large_arc == arc.sweep) -1.0 else 1.0;
        const coe = sign_coe * @sqrt(@abs((rxry * rxry - sum_of_sq) / sum_of_sq));
        const transformed_cx = coe * rxpy / ry;
        const transformed_cy = -coe * rypx / rx;

        // F6.5.3
        const center = V{
            .x = cos_phi * transformed_cx - sin_phi * transformed_cy + hs_x,
            .y = sin_phi * transformed_cx + cos_phi * transformed_cy + hs_y,
        };

        const start_v = V{ .x = (p.x - transformed_cx) / rx, .y = (p.y - transformed_cy) / ry };
        const end_v = V{ .x = (-p.x - transformed_cx) / rx, .y = (-p.y - transformed_cy) / ry };

        const start_angle = std.math.atan2(start_v.y, start_v.x);

        var sweep_angle = @rem(std.math.atan2(end_v.y, end_v.x) - start_angle, 2.0 * std.math.pi);

        if (arc.sweep and sweep_angle < 0.0) {
            sweep_angle += 2.0 * std.math.pi;
        } else if (!arc.sweep and sweep_angle > 0.0) {
            sweep_angle -= 2.0 * std.math.pi;
        }

        return .{
            .center = center,
            .radii = .{ .x = rx, .y = ry },
            .start_angle = start_angle,
            .sweep_angle = sweep_angle,
            .x_rotation = arc.x_rotation,
        };
    }
};

/// `f64::signum`: keeps the sign of zero and NaN.
fn signum(x: f64) f64 {
    if (std.math.isNan(x)) return x;
    return if (std.math.signbit(x)) -1.0 else 1.0;
}

/// Rotates `pt` about the origin by `angle` radians.
fn rotatePt(pt: V, angle: f64) V {
    const angle_sin = @sin(angle);
    const angle_cos = @cos(angle);
    return .{
        .x = pt.x * angle_cos - pt.y * angle_sin,
        .y = pt.x * angle_sin + pt.y * angle_cos,
    };
}

/// A point on the ellipse with these radii, rotated, at `angle`.
fn sampleEllipse(radii: V, x_rotation: f64, angle: f64) V {
    const angle_sin = @sin(angle);
    const angle_cos = @cos(angle);
    const u = radii.x * angle_cos;
    const v = radii.y * angle_sin;
    return rotatePt(.{ .x = u, .y = v }, x_rotation);
}

/// `Arc::append_iter` with `to_cubic_beziers`: the arc as cubic curves, each
/// appended to `builder`.
fn appendArc(arena: Allocator, builder: *Builder, arc: KArc, tolerance: f64) Allocator.Error!void {
    const sign = signum(arc.sweep_angle);
    const scaled_err = @max(arc.radii.x, arc.radii.y) / tolerance;
    // Number of subdivisions per ellipse based on error tolerance.
    // Note: this may slightly underestimate the error for quadrants.
    const n_err = @max(std.math.pow(f64, 1.1163 * scaled_err, 1.0 / 6.0), 3.999_999);
    const n_f = @ceil(n_err * @abs(arc.sweep_angle) * (1.0 / (2.0 * std.math.pi)));
    const angle_step = arc.sweep_angle / n_f;
    const n: usize = std.math.lossyCast(usize, n_f);
    const arm_len = (4.0 / 3.0) * @tan(@abs(0.25 * angle_step)) * sign;

    var angle0 = arc.start_angle;
    var p0 = sampleEllipse(arc.radii, arc.x_rotation, angle0);
    var idx: usize = 0;
    while (idx < n) : (idx += 1) {
        const angle1 = angle0 + angle_step;
        const p1 = V.add(p0, V.scale(arm_len, sampleEllipse(arc.radii, arc.x_rotation, angle0 + std.math.pi / 2.0)));
        const p3 = sampleEllipse(arc.radii, arc.x_rotation, angle1);
        const p2 = V.sub(p3, V.scale(arm_len, sampleEllipse(arc.radii, arc.x_rotation, angle1 + std.math.pi / 2.0)));
        angle0 = angle1;
        p0 = p3;

        const c1 = V.add(arc.center, p1);
        const c2 = V.add(arc.center, p2);
        const c3 = V.add(arc.center, p3);
        try builder.cubicTo(
            arena,
            @floatCast(c1.x),
            @floatCast(c1.y),
            @floatCast(c2.x),
            @floatCast(c2.y),
            @floatCast(c3.x),
            @floatCast(c3.y),
        );
    }
}
