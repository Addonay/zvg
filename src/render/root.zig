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

    const ctx: Context = .{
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

    const ctx: Context = .{
        .gpa = gpa,
        .max_bbox = max_bbox,
        .needed_bbox = IntRect.fromXywh(0, 0, size.width, size.height).?,
    };
    try renderOne(&ctx, node, ts, pixmap);

    return {};
}

pub fn renderNodes(ctx: *const Context, parent: *const tree.Group, transform: Transform, pixmap: *raster.PixmapMut) Allocator.Error!void {
    for (parent.children.items) |node| {
        try renderOne(ctx, node, transform, pixmap);
    }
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
        .gpa = ctx.gpa,
        .max_bbox = layer_max.roundOut() orelse return null,
        .needed_bbox = layer_needed.roundOut() orelse return null,
    };
    var layer = (try renderLayer(&layer_ctx, group, inv_rest.preConcat(ts))) orelse return null;
    defer layer.pixmap.deinit(ctx.gpa);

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

/// Renders an isolated group into a new layer, returning it and its position.
/// The caller frees the layer's pixmap.
fn renderLayer(ctx: *const Context, group: *const tree.Group, transform: Transform) Allocator.Error!?Layer {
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

    const ts = shift_ts.preConcat(transform);
    const neg_x = std.math.sub(i32, 0, ibbox.x) catch return null;
    const neg_y = std.math.sub(i32, 0, ibbox.y) catch return null;
    const sub_ctx: Context = .{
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
