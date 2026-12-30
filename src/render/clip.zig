//! Port of resvg/crates/resvg/src/clip.rs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const raster = @import("../raster/root.zig");
const pathlib = @import("../path/root.zig");
const tree = @import("../tree.zig");
const root = @import("root.zig");
const path_render = @import("path.zig");

/// Clips `pixmap` to the shape of a clip path: its children are drawn in
/// black, the result is used as an alpha mask.
pub fn apply(gpa: Allocator, clip: *const tree.ClipPath, transform: pathlib.Transform, pixmap: *raster.Pixmap) Allocator.Error!void {
    const size = pixmap.size();
    var clip_pixmap = (try raster.Pixmap.init(gpa, size.width, size.height)).?;
    defer clip_pixmap.deinit(gpa);

    {
        var clip_mut = clip_pixmap.asMut();
        try drawChildren(gpa, &clip.root, transform.preConcat(clip.transform), &clip_mut);
    }

    if (clip.clip_path) |sub| {
        try apply(gpa, sub, transform, pixmap);
    }

    var mask = try raster.Mask.fromPixmap(gpa, clip_pixmap.asRef(), .alpha);
    defer mask.deinit(gpa);
    pixmap.applyMask(&mask);
}

fn drawChildren(gpa: Allocator, parent: *const tree.Group, transform: pathlib.Transform, pixmap: *raster.PixmapMut) Allocator.Error!void {
    for (parent.children.items) |child| {
        switch (child) {
            .path => |path| {
                if (!path.visible) continue;

                // We could use any values here. They will not be used anyway.
                const ctx: root.Context = .{
                    .gpa = gpa,
                    .max_bbox = pathlib.IntRect.fromXywh(0, 0, 1, 1).?,
                    .needed_bbox = pathlib.IntRect.fromXywh(0, 0, 1, 1).?,
                };

                _ = try path_render.fillPath(&ctx, path, .source_over, transform, pixmap);
            },
            .text => |text| {
                try drawChildren(gpa, &text.flattened, transform, pixmap);
            },
            .group => |group| {
                const ts = transform.preConcat(group.transform);

                if (group.clip_path) |clip| {
                    // If a `clipPath` child also has a `clip-path`
                    // then we should render this child on a new canvas,
                    // clip it, and only then draw it to the `clipPath`.
                    _ = try clipGroup(gpa, group, clip, ts, pixmap);
                } else {
                    try drawChildren(gpa, group, ts, pixmap);
                }
            },
            .image => {},
        }
    }
}

fn clipGroup(gpa: Allocator, children: *const tree.Group, clip: *const tree.ClipPath, transform: pathlib.Transform, pixmap: *raster.PixmapMut) Allocator.Error!?void {
    const size = pixmap.size;
    var clip_pixmap = (try raster.Pixmap.init(gpa, size.width, size.height)).?;
    defer clip_pixmap.deinit(gpa);

    {
        var clip_mut = clip_pixmap.asMut();
        try drawChildren(gpa, children, transform, &clip_mut);
    }
    try apply(gpa, clip, transform, &clip_pixmap);

    const paint: raster.PixmapPaint = .default;
    try pixmap.drawPixmap(gpa, 0, 0, clip_pixmap.asRef(), &paint, .identity, null);

    return {};
}
