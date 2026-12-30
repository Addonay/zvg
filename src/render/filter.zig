//! Port of resvg/src/filter.rs: runs a filter on a layer, and renders the
//! content of `feImage` nodes for the filter code.
const std = @import("std");
const Allocator = std.mem.Allocator;
const filter = @import("../filter/root.zig");
const types = @import("../filter/types.zig");
const core = @import("../filter/core.zig");
const raster = @import("../raster/root.zig");
const pathlib = @import("../path/root.zig");
const tree = @import("../tree.zig");
const render = @import("root.zig");

/// What `renderImage` needs from the call to `apply`.
const Renderer = struct {
    gpa: Allocator,
    transform: filter.Transform,
};

/// Filters `source` in place with `ts` mapping user space to its pixels.
pub fn apply(gpa: Allocator, f: *const types.Filter, ts: pathlib.Transform, source: *raster.Pixmap) Allocator.Error!void {
    const scale = ts.getScale();
    const transform: filter.Transform = .init(scale[0], scale[1], ts.tx, ts.ty);

    const pixmap = filter.PixmapMut.fromData(source.data, source.width, source.height);
    const renderer: Renderer = .{ .gpa = gpa, .transform = transform };
    try filter.apply(gpa, f, pixmap, transform, renderer, renderImage);
}

fn renderImage(renderer: Renderer, root: *const tree.Group, subregion: types.Rect, rect: core.IntRect, data: []u8) Allocator.Error!void {
    const width = rect.width();
    const height = rect.height();
    var target = raster.PixmapMut.fromBytes(data, width, height) orelse return;

    const transform = renderer.transform;
    // usvg places the content relative to the top-left corner of the subregion.
    const ts = pathlib.Transform.fromRow(
        transform.sx,
        0.0,
        0.0,
        transform.sy,
        subregion.x * transform.sx + transform.tx - @as(f32, @floatFromInt(rect.x0)),
        subregion.y * transform.sy + transform.ty - @as(f32, @floatFromInt(rect.y0)),
    );
    // The caller only renders non-empty rects, which always make a valid rect.
    const bbox = raster.IntRect.fromXywh(0, 0, width, height).?;
    const ctx: render.Context = .{
        .gpa = renderer.gpa,
        .max_bbox = bbox,
        .needed_bbox = bbox,
    };

    try render.renderNodes(&ctx, root, ts, &target);
}
