//! Port of usvg/src/text/flatten.rs: turns the laid-out glyphs of a text into
//! paths, groups and pictures, and works out the stroke box of the result.
const std = @import("std");
const Allocator = std.mem.Allocator;
const tree = @import("../tree.zig");
const pathlib = @import("../path/root.zig");
const cache = @import("cache.zig");
const layout = @import("layout.zig");

const Transform = pathlib.Transform;
const FontCache = cache.FontCache;

fn resolveRenderingMode(text: *const tree.Text) tree.ShapeRendering {
    return switch (text.rendering_mode) {
        .optimize_speed => .crisp_edges,
        .optimize_legibility => .geometric_precision,
        .geometric_precision => .geometric_precision,
    };
}

/// Turns the path being built into a path node, and clears the builder.
fn pushOutlinePaths(
    arena: Allocator,
    span: *const layout.Span,
    builder: *pathlib.PathBuilder,
    new_children: *std.ArrayList(tree.Node),
    rendering_mode: tree.ShapeRendering,
    abs_transform: Transform,
) Allocator.Error!void {
    const taken = builder.*;
    builder.* = .init;

    if (try taken.finish(arena)) |data| {
        const ptr = try arena.create(pathlib.Path);
        ptr.* = data;
        const path = try arena.create(tree.Path);
        path.* = .{
            .visible = span.visible,
            .fill = span.fill,
            .stroke = span.stroke,
            .paint_order = span.paint_order,
            .rendering_mode = rendering_mode,
            .data = ptr,
            .abs_transform = abs_transform,
        };
        try new_children.append(arena, .{ .path = path });
    }
}

/// A group with one child, placed by `transform`.
fn wrapInGroup(arena: Allocator, transform: Transform, child: tree.Node) Allocator.Error!tree.Node {
    const group = try arena.create(tree.Group);
    group.* = .{ .transform = transform };
    try group.children.append(arena, child);
    return .{ .group = group };
}

pub const Flattened = struct {
    group: tree.Group,
    stroke_bbox: pathlib.NonZeroRect,
};

/// Rust `flatten`: the text's span decorations and glyphs as one group, and
/// the stroke box of that group. Null if the group has no box.
pub fn flatten(arena: Allocator, text: *tree.Text, fonts: *FontCache) Allocator.Error!?Flattened {
    var new_children: std.ArrayList(tree.Node) = .empty;

    const abs_transform = text.abs_transform;
    const rendering_mode = resolveRenderingMode(text);

    for (text.layouted) |*span| {
        if (span.overline) |path| {
            const copy = try arena.create(tree.Path);
            copy.* = path.*;
            copy.rendering_mode = rendering_mode;
            try new_children.append(arena, .{ .path = copy });
        }

        if (span.underline) |path| {
            const copy = try arena.create(tree.Path);
            copy.* = path.*;
            copy.rendering_mode = rendering_mode;
            try new_children.append(arena, .{ .path = copy });
        }

        // Instead of always processing each glyph separately, we always collect
        // as many outline glyphs as possible by pushing them into the span_builder
        // and only if we encounter a different glyph, or we reach the very end of the
        // span to we push the actual outline paths into new_children. This way, we don't need
        // to create a new path for every glyph if we have many consecutive glyphs
        // with just outlines (which is the most common case).
        var span_builder: pathlib.PathBuilder = .init;

        const variations = try cache.withOpticalSizing(arena, span.variations, span.font_optical_sizing, span.font_size);

        for (span.positioned_glyphs) |glyph| {
            // A (best-effort conversion of a) COLR glyph.
            if (try fonts.colrTree(arena, glyph.font, glyph.id, variations)) |colr_tree| {
                const group = try arena.create(tree.Group);
                group.* = .{ .transform = glyph.colrTransform() };
                const root = try arena.create(tree.Group);
                root.* = colr_tree.root;
                // TODO: Probably need to update abs_transform of children? Same
                // for SVG and bitmap glyphs.
                try group.children.append(arena, .{ .group = root });

                try new_children.append(arena, .{ .group = group });
            }
            // An SVG glyph. Will return the usvg node containing the glyph descriptions.
            else if (try fonts.svg(arena, glyph.font, glyph.id)) |node| {
                try pushOutlinePaths(arena, span, &span_builder, &new_children, rendering_mode, abs_transform);

                try new_children.append(arena, try wrapInGroup(arena, glyph.svgTransform(), node));
            }
            // A bitmap glyph.
            else if (try fonts.raster(arena, glyph.font, glyph.id)) |img| {
                try pushOutlinePaths(arena, span, &span_builder, &new_children, rendering_mode, abs_transform);

                const transform = if (img.is_sbix)
                    glyph.sbixTransform(
                        @floatFromInt(img.x),
                        @floatFromInt(img.y),
                        img.bearing_x,
                        img.bearing_y,
                        @floatFromInt(img.pixels_per_em),
                        img.image.size.height,
                    )
                else
                    glyph.cbdtTransform(@floatFromInt(img.x), @floatFromInt(img.y), @floatFromInt(img.pixels_per_em));

                const picture = try arena.create(tree.Image);
                picture.* = img.image;
                try new_children.append(arena, try wrapInGroup(arena, transform, .{ .image = picture }));
            } else {
                const outline = try fonts.outline(arena, glyph.font, glyph.id, variations);

                if (outline) |p| {
                    if (try p.transform(arena, glyph.outlineTransform())) |outlined| {
                        try span_builder.pushPath(arena, &outlined);
                    }
                }
            }
        }

        try pushOutlinePaths(arena, span, &span_builder, &new_children, rendering_mode, abs_transform);

        if (span.line_through) |path| {
            const copy = try arena.create(tree.Path);
            copy.* = path.*;
            copy.rendering_mode = rendering_mode;
            try new_children.append(arena, .{ .path = copy });
        }
    }

    var group: tree.Group = .{ .id = text.id };
    for (new_children.items) |child| {
        try group.children.append(arena, child);
    }

    const stroke_bbox = (try group.strokeBoundingBox(arena)) orelse return null;
    const nonzero = stroke_bbox.toNonZeroRect() orelse return null;
    return .{ .group = group, .stroke_bbox = nonzero };
}
