//! Port of resvg/crates/resvg/src/{lib,render}.rs: the entry points, and the
//! walk over the tree that draws groups, paths, pictures and flattened text.
//! Groups that need isolating are drawn into a layer and put back with their
//! opacity, blend mode, filters, clip and mask.
const std = @import("std");
const Allocator = std.mem.Allocator;
const raster = @import("../raster/root.zig");
const pathlib = @import("../path/root.zig");
const tree = @import("../tree.zig");
const geom = @import("geom.zig");
const clip = @import("clip.zig");
const mask = @import("mask.zig");
const path = @import("path.zig");
const image = @import("image.zig");
const render_filter = @import("filter.zig");

const Transform = pathlib.Transform;
const IntRect = pathlib.IntRect;

const log = std.log.scoped(.zvg);

pub const png = @import("png.zig");

/// What the walk carries down: the allocator for layers, the largest area a
/// filter may use, and the part of the target that can be seen.
pub const Context = struct {
    coverage: ?*@import("../raster/scan/path_aa.zig").Cache = null,
    gpa: Allocator,
    max_bbox: IntRect,
    /// The part of the target pixmap that contributes to the final image.
    needed_bbox: IntRect,
};

/// Renders a tree onto the pixmap.
///
/// `transform` will be used as a root transform.
/// Can be used to position SVG inside the `pixmap`.
///
/// The produced content is in the sRGB color space.
pub fn render(gpa: Allocator, svg: *const tree.Tree, transform: Transform, pixmap: *raster.PixmapMut) Allocator.Error!void {
    const size = pixmap.size;
    const max_bbox = maxFilterBbox(size.width, size.height);

    var cache: @import("../raster/scan/path_aa.zig").Cache = .{};
    const ctx: Context = .{
        .coverage = &cache,
        .gpa = gpa,
        .max_bbox = max_bbox,
        .needed_bbox = IntRect.fromXywh(0, 0, size.width, size.height).?,
    };
    try renderNodes(&ctx, &svg.root, transform, pixmap);
}

/// Renders a node onto the pixmap.
///
/// `transform` will be used as a root transform.
/// Can be used to position SVG inside the `pixmap`.
///
/// The expected pixmap size can be retrieved from `usvg::Node::abs_layer_bounding_box()`.
///
/// Returns `null` when `node` has a zero size.
///
/// The produced content is in the sRGB color space.
pub fn renderNode(gpa: Allocator, node: tree.Node, transform: Transform, pixmap: *raster.PixmapMut) Allocator.Error!?void {
    const bbox = (try node.absLayerBoundingBox(gpa)) orelse return null;

    const size = pixmap.size;
    const max_bbox = maxFilterBbox(size.width, size.height);

    const ts = transform.preTranslate(-bbox.x(), -bbox.y());

    var cache: @import("../raster/scan/path_aa.zig").Cache = .{};
    const ctx: Context = .{
        .coverage = &cache,
        .gpa = gpa,
        .max_bbox = max_bbox,
        .needed_bbox = IntRect.fromXywh(0, 0, size.width, size.height).?,
    };
    try renderOne(&ctx, node, ts, pixmap);

    return {};
}

pub fn renderNodes(ctx: *const Context, parent: *const tree.Group, transform: Transform, pixmap: *raster.PixmapMut) Allocator.Error!void {
    var nodes = parent.children.items;
    // Previous siblings cannot contribute through a fully opaque cover.
    var i = nodes.len;
    while (i > 1) {
        i -= 1;
        const node = nodes[i];
        if (node != .path) continue;
        const fill = coveringFill(node.path, transform, pixmap) orelse continue;
        if (fill.opacity != 1) continue;
        switch (fill.paint) {
            .color => {},
            .linear_gradient => |lg| {
                var arena = std.heap.ArenaAllocator.init(ctx.gpa);
                defer arena.deinit();
                var shader = (try path.convertLinearGradient(arena.allocator(), lg, 1)) orelse continue;
                if (!shader.isOpaque()) continue;
                shader.transform(transform);
                if (shader == .linear_gradient and shader.linear_gradient.base.transform.invert() == null) continue;
            },
            else => continue,
        }
        nodes = nodes[i..];
        break;
    }
    if (nodes.len >= 2) nodes = nodes[try flatPrefix(ctx, nodes, transform, pixmap)..];
    for (nodes) |node| try renderOne(ctx, node, transform, pixmap);
}

fn rectBounds(shape: *const tree.Path, ts: Transform) ?IntRect {
    if (ts.hasSkew()) return null;
    const data = shape.data;
    if (!std.mem.eql(pathlib.PathVerb, data.verbs, &.{ .move, .line, .line, .line, .close }) or data.points.len != 4) return null;
    const p = data.points;
    if (p[0].y != p[1].y or p[1].x != p[2].x or p[2].y != p[3].y or p[3].x != p[0].x) return null;
    const bounds = data.bounds.transform(ts) orelse return null;
    for ([_]f32{ bounds.left, bounds.top, bounds.right, bounds.bottom }) |v| {
        if (@abs(v) > 32767 or @trunc(v) != v) return null;
    }
    return bounds.roundOut();
}

fn coveringFill(shape: *const tree.Path, ts: Transform, dst: *const raster.PixmapMut) ?tree.Fill {
    if (!shape.visible or shape.stroke != null or dst.size.width > 8191 or dst.size.height > 8191) return null;
    const fill = shape.fill orelse return null;
    const box = rectBounds(shape, ts) orelse return null;
    if (box.x != 0 or box.y != 0 or box.width != dst.size.width or box.height != dst.size.height) return null;
    return fill;
}

// A sequence of uniform background paints maps identical destination pixels
// to identical colors. Render a single sample through the normal blenders
// to preserve the separate rounding rules for opacity and fill-opacity.
fn flatPrefix(ctx: *const Context, nodes: []const tree.Node, ts: Transform, dst: *raster.PixmapMut) Allocator.Error!usize {
    var count: usize = 0;
    for (nodes) |node| {
        const fill = switch (node) {
            .path => |shape| coveringFill(shape, ts, dst) orelse break,
            .group => |g| blk: {
                if (g.filters.len != 0 or g.mask != null or g.clip_path != null or g.blend_mode != .normal or
                    !(g.opacity >= 0 and g.opacity <= 1) or g.children.items.len != 1 or g.children.items[0] != .path) break;
                const f = coveringFill(g.children.items[0].path, ts.preConcat(g.transform), dst) orelse break;
                if (f.opacity != 1) break;
                break :blk f;
            },
            else => break,
        };
        if (fill.paint != .color) break;
        count += 1;
    }
    if (count < 2 or dst.data.len < 1024) return 0;
    const len = @as(usize, dst.size.width) * dst.size.height * 4;
    const words: []align(1) u32 = std.mem.bytesAsSlice(u32, dst.data[0..len]);
    const first = words[0];
    var j: usize = 0;
    while (j + 16 <= words.len) : (j += 16) {
        const v: @Vector(16, u32) = words[j..][0..16].*;
        if (@reduce(.Or, v != @as(@Vector(16, u32), @splat(first)))) return 0;
    }
    for (words[j..]) |word| if (word != first) return 0;
    var sample = dst.data[0..4].*;
    var target = raster.PixmapMut.fromBytes(&sample, 1, 1).?;
    for (nodes[0..count]) |node| try renderOne(ctx, node, ts, &target);
    @memset(words, @as(u32, @bitCast(sample)));
    return count;
}

fn renderOne(ctx: *const Context, node: tree.Node, transform: Transform, pixmap: *raster.PixmapMut) Allocator.Error!void {
    switch (node) {
        .group => |group| {
            _ = try renderGroup(ctx, group, transform, pixmap);
        },
        .path => |p| {
            try path.render(ctx, p, .source_over, transform, pixmap);
        },
        .image => |i| {
            try image.render(ctx.gpa, i, transform, pixmap);
        },
        .text => |text| {
            _ = try renderGroup(ctx, &text.flattened, transform, pixmap);
        },
    }
}

fn renderGroup(ctx: *const Context, group: *const tree.Group, transform: Transform, pixmap: *raster.PixmapMut) Allocator.Error!?void {
    const ts = transform.preConcat(group.transform);

    if (!group.shouldIsolate()) {
        try renderNodes(ctx, group, ts, pixmap);
        return {};
    }

    if (solidRectLayer(group, ts, pixmap)) return {};

    const rest: Transform = if (group.filters.len == 0) .identity else blk: {
        const sx = std.math.hypot(ts.sx, ts.ky);
        const sy = std.math.hypot(ts.kx, ts.sy);
        break :blk .fromRow(
            ts.sx / sx,
            ts.ky / sx,
            ts.kx / sy,
            ts.sy / sy,
            0.0,
            0.0,
        );
    };
    const inv_rest = rest.invert() orelse return null;

    const layer_max = ctx.max_bbox.toRect().transform(inv_rest) orelse return null;
    const layer_needed = ctx.needed_bbox.toRect().transform(inv_rest) orelse return null;
    const layer_ctx: Context = .{
        .coverage = ctx.coverage,
        .gpa = ctx.gpa,
        .max_bbox = layer_max.roundOut() orelse return null,
        .needed_bbox = layer_needed.roundOut() orelse return null,
    };
    const layout = (try layerLayout(&layer_ctx, group, inv_rest.preConcat(ts))) orelse return null;
    if (try IsolatedFill.draw(ctx, group, layout, pixmap)) return {};
    var layer = (try renderLayer(&layer_ctx, group, layout)) orelse return null;
    defer layer.pixmap.deinit(ctx.gpa);

    // Integer translation reduces the pattern sampler to a contiguous copy.
    if (rest.isIdentity() and group.blend_mode == .normal and group.opacity >= 0 and group.opacity <= 1) {
        compositeLayer(pixmap, &layer, group.opacity);
        return {};
    }

    var arena: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena.deinit();

    var paint = raster.Paint.default;
    paint.shader = raster.Pattern.init(
        layer.pixmap.asRef(),
        .pad,
        .bilinear,
        group.opacity,
        .fromTranslate(@floatFromInt(layer.ibbox.x), @floatFromInt(layer.ibbox.y)),
    );
    paint.blend_mode = convertBlendMode(group.blend_mode);
    paint.anti_alias = true;

    const rect_path = try pathlib.PathBuilder.fromRect(arena.allocator(), layer.ibbox.toRect());
    try pixmap.fillPath(ctx.gpa, &rect_path, &paint, .winding, rest, null);

    return {};
}

const Layer = struct {
    pixmap: raster.Pixmap,
    ibbox: IntRect,
};

const Layout = struct { ibbox: IntRect, ts: Transform };

fn layerLayout(ctx: *const Context, group: *const tree.Group, transform: Transform) Allocator.Error!?Layout {
    const layer_bbox = (try group.layerBoundingBox(ctx.gpa)) orelse return null;
    const bbox = layer_bbox.transform(transform) orelse return null;

    var ibbox: IntRect = undefined;
    if (group.filters.len == 0) {
        // Convert group bbox into an integer one, expanding each side outwards by 2px
        // to make sure that anti-aliased pixels would not be clipped.
        const x = std.math.sub(i32, std.math.lossyCast(i32, @floor(bbox.x())), 2) catch return null;
        const y = std.math.sub(i32, std.math.lossyCast(i32, @floor(bbox.y())), 2) catch return null;
        const w = std.math.add(u32, std.math.lossyCast(u32, @ceil(bbox.width())), 4) catch return null;
        const h = std.math.add(u32, std.math.lossyCast(u32, @ceil(bbox.height())), 4) catch return null;
        ibbox = IntRect.fromXywh(x, y, w, h) orelse return null;
    } else {
        // The bounding box for groups with filters is special and should not be expanded by 2px,
        // because it's already acting as a clipping region.
        // Make sure our filter region is not bigger than 5x the canvas size.
        // This is required mainly to prevent huge filter regions that would tank the performance.
        // It should not affect the final result in any way.
        const r = bbox.toRect().roundOut() orelse return null;
        ibbox = geom.fitToRect(r, ctx.max_bbox) orelse return null;
    }

    // Without filters, every pixel of the layer only affects the same pixel of the target,
    // so the parts that don't contribute to the final image can be skipped.
    if (group.filters.len == 0) {
        ibbox = geom.fitToRect(ibbox, ctx.needed_bbox) orelse return null;
    }

    const shift_ts = blk: {
        // Original shift.
        var dx = bbox.x();
        var dy = bbox.y();

        // Account for subpixel positioned layers.
        dx -= bbox.x() - @as(f32, @floatFromInt(ibbox.x));
        dy -= bbox.y() - @as(f32, @floatFromInt(ibbox.y));

        break :blk Transform.fromTranslate(-dx, -dy);
    };

    return .{ .ibbox = ibbox, .ts = shift_ts.preConcat(transform) };
}

fn renderLayer(ctx: *const Context, group: *const tree.Group, layout: Layout) Allocator.Error!?Layer {
    const ibbox = layout.ibbox;
    const ts = layout.ts;
    const neg_x = std.math.sub(i32, 0, ibbox.x) catch return null;
    const neg_y = std.math.sub(i32, 0, ibbox.y) catch return null;
    const sub_ctx: Context = .{
        .coverage = ctx.coverage,
        .gpa = ctx.gpa,
        .max_bbox = ctx.max_bbox.translate(neg_x, neg_y) orelse return null,
        .needed_bbox = IntRect.fromXywh(0, 0, ibbox.width, ibbox.height) orelse return null,
    };

    var sub_pixmap = (try raster.Pixmap.init(ctx.gpa, ibbox.width, ibbox.height)) orelse {
        log.warn("Failed to allocate a group layer for: {any}.", .{ibbox});
        return null;
    };
    var keep = false;
    defer if (!keep) sub_pixmap.deinit(ctx.gpa);

    {
        var sub_mut = sub_pixmap.asMut();
        try renderNodes(&sub_ctx, group, ts, &sub_mut);
    }

    for (group.filters) |flt| {
        try render_filter.apply(ctx.gpa, flt, ts, &sub_pixmap);
    }

    if (group.clip_path) |clip_path| {
        try clip.apply(ctx.gpa, clip_path, ts, &sub_pixmap);
    }

    if (group.mask) |m| {
        try mask.apply(ctx.gpa, &sub_ctx, m, ts, &sub_pixmap);
    }

    keep = true;
    return .{ .pixmap = sub_pixmap, .ibbox = ibbox };
}

fn convertBlendMode(m: tree.BlendMode) raster.BlendMode {
    return switch (m) {
        .normal => .source_over,
        .multiply => .multiply,
        .screen => .screen,
        .overlay => .overlay,
        .darken => .darken,
        .lighten => .lighten,
        .color_dodge => .color_dodge,
        .color_burn => .color_burn,
        .hard_light => .hard_light,
        .soft_light => .soft_light,
        .difference => .difference,
        .exclusion => .exclusion,
        .hue => .hue,
        .saturation => .saturation,
        .color => .color,
        .luminosity => .luminosity,
        .plus_lighter => .plus,
    };
}

fn maxFilterBbox(width: u32, height: u32) IntRect {
    const w: i32 = std.math.cast(i32, width) orelse std.math.maxInt(i32);
    const h: i32 = std.math.cast(i32, height) orelse std.math.maxInt(i32);
    return IntRect.fromXywh(
        w *| -2,
        h *| -2,
        width *| 5,
        height *| 5,
    ) orelse IntRect.fromLtrb(
        std.math.minInt(i32) / 2,
        std.math.minInt(i32) / 2,
        std.math.maxInt(i32) / 2,
        std.math.maxInt(i32) / 2,
    ).?;
}

test "max filter bbox is clamped" {
    const bbox = maxFilterBbox(std.math.maxInt(u32), std.math.maxInt(u32));
    try std.testing.expectEqual(std.math.minInt(i32) / 2, bbox.left());
    try std.testing.expectEqual(std.math.minInt(i32) / 2, bbox.top());
    try std.testing.expectEqual(std.math.maxInt(i32) / 2, bbox.right());
    try std.testing.expectEqual(std.math.maxInt(i32) / 2, bbox.bottom());
}

test "filter bbox outside the integer rect does not panic" {
    const parser = @import("../parser/root.zig");
    const options = @import("../options.zig");
    const gpa = std.testing.allocator;

    const svg =
        \\<svg filter="url(#f)"><filter id="f" x="2em"><feFlood/></filter><path d="M0 0H1e8V1"/></svg>
    ;
    var opts: options.Options = .{};
    const doc = try parser.parse(gpa, svg, &opts);
    defer doc.deinit();

    // Just make sure we don't panic.
    var pixmap = (try raster.Pixmap.init(gpa, 1, 1)).?;
    defer pixmap.deinit(gpa);
    var pixmap_mut = pixmap.asMut();
    try render(gpa, doc, .identity, &pixmap_mut);
}

// For a single opaque fill with integer edges the layer contains only
// the source color and transparent padding. Keep group opacity in highp:
// folding it into fill opacity would change coverage and rounding.
fn solidRectLayer(group: *const tree.Group, ts: Transform, dst: *raster.PixmapMut) bool {
    if (group.children.items.len != 1 or group.filters.len != 0 or group.mask != null or
        group.clip_path != null or group.blend_mode != .normal or ts.hasSkew() or
        !(group.opacity >= 0 and group.opacity <= 1)) return false;
    const node = group.children.items[0];
    if (node != .path) return false;
    const shape = node.path;
    if (!shape.visible or shape.stroke != null) return false;
    const fill = shape.fill orelse return false;
    if (fill.paint != .color or fill.opacity != 1) return false;
    const box = rectBounds(shape, ts) orelse return false;
    const visible = box.intersect(dst.size.toIntRect(0, 0) orelse return false) orelse return true;
    const c = fill.paint.color;
    const pixel = [4]u8{ c.red, c.green, c.blue, 255 };
    const x: usize = @intCast(visible.x);
    const y: usize = @intCast(visible.y);
    const bytes = @as(usize, visible.width) * 4;
    for (0..visible.height) |dy| {
        const row = dst.data[((y + dy) * dst.size.width + x) * 4 ..][0..bytes];
        blendSolid(row, pixel, group.opacity);
    }
    return true;
}

fn blendSolid(row: []u8, pixel: [4]u8, opacity: f32) void {
    const block = pixel ++ pixel ++ pixel ++ pixel;
    const bytes = row.len;
    var i: usize = 0;
    // Flat backgrounds are common. Blend one pixel for a uniform cache line.
    while (i + 64 <= bytes) : (i += 64) {
        const words: *align(1) [16]u32 = @ptrCast(row[i..][0..64]);
        const values: @Vector(16, u32) = words.*;
        if (@reduce(.And, values == @as(@Vector(16, u32), @splat(values[0])))) {
            compositeBlock(4, row[i..][0..4], &pixel, opacity);
            @memset(words, words[0]);
        } else {
            inline for (0..4) |k| compositeBlock(16, row[i + k * 16 ..][0..16], &block, opacity);
        }
    }
    while (i + 16 <= bytes) : (i += 16) compositeBlock(16, row[i..][0..16], &block, opacity);
    while (i < bytes) : (i += 4) compositeBlock(4, row[i..][0..4], &pixel, opacity);
}

// A single fill has no overlapping paint operations. Its isolated layer can
// be consumed as coverage runs, preserving the intermediate RGBA8 rounding.
const IsolatedFill = struct {
    dst: *raster.PixmapMut,
    origin: usize,
    color: @Vector(4, u16),
    opacity: f32,

    fn draw(context: *const Context, group: *const tree.Group, layout: Layout, dst: *raster.PixmapMut) Allocator.Error!bool {
        const gpa = context.gpa;
        const box = layout.ibbox;
        if (group.children.items.len != 1 or group.filters.len != 0 or group.clip_path != null or
            group.mask != null or group.blend_mode != .normal or !(group.opacity >= 0 and group.opacity <= 1) or
            box.width > 8191 or box.height > 8191 or box.x < 0 or box.y < 0 or
            box.right() > dst.size.width or box.bottom() > dst.size.height) return false;
        const node = group.children.items[0];
        if (node != .path) return false;
        const shape = node.path;
        if (!shape.visible or shape.stroke != null or !shape.rendering_mode.useShapeAntialiasing()) return false;
        const fill = shape.fill orelse return false;
        if (fill.paint != .color or fill.opacity != 1) return false;
        const c = fill.paint.color;
        const painter = @import("../raster/painter.zig");
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const local = (try shape.data.transform(arena.allocator(), layout.ts)) orelse return false;
        if (painter.isNearlyZero(local.bounds.width()) or painter.isNearlyZero(local.bounds.height()) or
            painter.isTooBigForMath(&local)) return false;

        var self: IsolatedFill = .{
            .dst = dst,
            .origin = @as(usize, @intCast(box.y)) * dst.size.width + @as(usize, @intCast(box.x)),
            .color = .{ c.red, c.green, c.blue, 255 },
            .opacity = group.opacity,
        };
        const clip_rect = @import("../raster/geom.zig").ScreenIntRect.fromXywhSafe(0, 0, box.width, box.height);
        const rule: raster.FillRule = if (fill.rule == .non_zero) .winding else .even_odd;
        try @import("../raster/scan/path_aa.zig").fillCached(arena.allocator(), &local, rule, &clip_rect, .{ .ctx = &self, .vtable = &.{ .blitAntiH = blendRuns } }, context.coverage);
        return true;
    }

    fn blendRuns(ctx: *anyopaque, x: u32, y: u32, aa: []u8, runs: []@import("../raster/alpha_runs.zig").AlphaRun) void {
        const self: *IsolatedFill = @ptrCast(@alignCast(ctx));
        const row = self.dst.data[(self.origin + @as(usize, y) * self.dst.size.width + x) * 4 ..];
        var pos: usize = 0;
        while (runs[pos]) |width| : (pos += width) {
            if (aa[pos] == 0) continue;
            const V = @Vector(4, u16);
            const pixel: [4]u8 = @as(@Vector(4, u8), @truncate((self.color * @as(V, @splat(aa[pos])) + @as(V, @splat(255))) >> @splat(8)));
            blendSolid(row[pos * 4 ..][0 .. @as(usize, width) * 4], pixel, self.opacity);
        }
    }
};

fn compositeLayer(dst: *raster.PixmapMut, layer: *const Layer, opacity: f32) void {
    const box = layer.ibbox;
    const visible = box.intersect(dst.size.toIntRect(0, 0) orelse return) orelse return;
    const sx: usize = @intCast(visible.x - box.x);
    const sy: usize = @intCast(visible.y - box.y);
    const dx: usize = @intCast(visible.x);
    const dy: usize = @intCast(visible.y);
    const len: usize = @as(usize, visible.width) * 4;
    for (0..visible.height) |y| {
        const src = layer.pixmap.data[((sy + y) * box.width + sx) * 4 ..][0..len];
        const out = dst.data[((dy + y) * dst.size.width + dx) * 4 ..][0..len];
        var i: usize = 0;
        while (i + 16 <= len) : (i += 16) compositeBlock(16, out[i..][0..16], src[i..][0..16], opacity);
        while (i < len) : (i += 4) compositeBlock(4, out[i..][0..4], src[i..][0..4], opacity);
    }
}

// Match highp's normalized source-over operation order, including ties to even.
// At 2^23 adjacent f32 values differ by one, so the low byte holds the rounded channel.
inline fn compositeBlock(comptime n: usize, dst: *[n]u8, src: *const [n]u8, opacity: f32) void {
    const V = @Vector(n, f32);
    const factor: V = @splat(1.0 / 255.0);
    const s = @as(V, @floatFromInt(@as(@Vector(n, u8), src.*))) * factor * @as(V, @splat(opacity));
    const d = @as(V, @floatFromInt(@as(@Vector(n, u8), dst.*))) * factor;
    var alpha: V = undefined;
    inline for (0..n) |i| alpha[i] = s[i | 3];
    const one: V = @splat(1);
    const result = @min(one, d * (one - alpha) + s);
    const bits: @Vector(n, u32) = @bitCast(result * @as(V, @splat(255)) + @as(V, @splat(8388608)));
    dst.* = @as(@Vector(n, u8), @truncate(bits));
}

test "layer compositor matches high precision source-over and ties to even" {
    const highp = @import("../raster/pipeline/highp.zig");
    const src = [_]u8{ 1, 3, 5, 255, 0, 0, 0, 0, 21, 92, 112, 134, 255, 255, 255, 255 };
    const initial = [_]u8{ 0, 0, 0, 0, 20, 50, 128, 220, 9, 125, 130, 171, 18, 31, 125, 178 };
    const scale: f32 = 1.0 / 255.0;
    for (0..257) |k| {
        const opacity = @as(f32, @floatFromInt(k)) / 256;
        var out = initial;
        compositeBlock(16, &out, &src, opacity);
        for (initial, src, out, 0..) |d, s, actual, i| {
            const a = @as(f32, @floatFromInt(src[i | 3])) * scale * opacity;
            const v = @as(f32, @floatFromInt(d)) * scale * (1 - a) + @as(f32, @floatFromInt(s)) * scale * opacity;
            try std.testing.expectEqual(@as(u8, @intFromFloat(highp.roundLane(@min(v, 1) * 255))), actual);
        }
    }
}

test "isolated rectangle matches a clipped layer on flat and varying pixels" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const bounds = IntRect.fromXywh(-2, 1, 41, 2).?;
    const data = try pathlib.PathBuilder.fromRect(arena.allocator(), bounds.toRect());
    var shape: tree.Path = .{ .data = &data, .fill = .{ .paint = .{ .color = .rgb(3, 122, 201) } } };
    var group: tree.Group = .{ .opacity = 0.5 };
    try group.children.append(arena.allocator(), .{ .path = &shape });
    var layer: Layer = .{ .ibbox = bounds, .pixmap = (try raster.Pixmap.init(gpa, 41, 2)).? };
    defer layer.pixmap.deinit(gpa);
    layer.pixmap.fill(.fromRgba8(3, 122, 201, 255));
    var actual = (try raster.Pixmap.init(gpa, 43, 4)).?;
    defer actual.deinit(gpa);
    for (actual.pixelsMut()[43..86], 0..) |*pixel, i| {
        pixel.* = .fromRgbaUnchecked(@intCast(i), 0, 0, 128);
    }
    var expected = try actual.clone(gpa);
    defer expected.deinit(gpa);
    var dest = actual.asMut();
    var reference = expected.asMut();
    try std.testing.expect(solidRectLayer(&group, .identity, &dest));
    compositeLayer(&reference, &layer, group.opacity);
    try std.testing.expectEqualSlices(u8, expected.data, actual.data);
    try std.testing.expect(!solidRectLayer(&group, .fromTranslate(0.5, 0), &dest));
}

test "translated coverage is independent of paint and preserves subpixel changes" {
    const gpa = std.testing.allocator;
    const parser = @import("../parser/root.zig");
    const svg =
        \\<svg xmlns="http://www.w3.org/2000/svg" width="150" height="45">
        \\<circle cx="20" cy="21" r="12.5" fill="#3938a1"/>
        \\<circle cx="53" cy="22" r="12.5" fill="#31702a"/>
        \\<circle cx="87.125" cy="20" r="12.5" fill="#dd034f"/>
        \\<circle cx="121.125" cy="20" r="12.5" fill="#ff033a" opacity=".23"/>
        \\<path d="M1 1Q11 38 21 1Z" fill="red"/>
        \\<path d="M36 3Q46 40 56 3Z" fill="blue"/>
        \\</svg>
    ;
    const doc = try parser.parse(gpa, svg, &.{});
    defer doc.deinit();
    var pm = (try raster.Pixmap.init(gpa, 150, 45)).?;
    defer pm.deinit(gpa);
    var reference = try pm.clone(gpa);
    defer reference.deinit(gpa);
    var view = pm.asMut();
    var uncached = reference.asMut();
    try render(gpa, doc, .identity, &view);
    const ctx: Context = .{ .gpa = gpa, .needed_bbox = IntRect.fromXywh(0, 0, 150, 45).?, .max_bbox = maxFilterBbox(150, 45) };
    try renderNodes(&ctx, &doc.root, .identity, &uncached);
    try std.testing.expectEqualSlices(u8, reference.data, pm.data);
}
